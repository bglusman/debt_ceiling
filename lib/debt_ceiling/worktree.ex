defmodule DebtCeiling.Worktree do
  @moduledoc false
  # A temporary checkout of a commit, for running sources on the base side of a ledger rule.
  #
  # Each checkout is a `git worktree` at its own path,
  # `<root>/_build/debt_ceiling/worktrees/<sha>-<os pid>-<unique integer>`, so runs at the same time do
  # not share one. It is made with hooks and the Git LFS filter off, and removed when the function
  # returns, raises, throws or exits.
  #
  # Before a checkout, what crashed runs left in that directory is cleared, and nothing else: no
  # repository-wide `git worktree prune`, which would also forget the user's own stale worktrees.
  #
  #   * A registered worktree under the directory whose directory is gone is forgotten
  #     (`git worktree remove --force`, or, when git refuses, by deleting its admin directory after
  #     checking that it points into the directory).
  #   * A directory there that git does not know is deleted once it is a minute old. A younger one may
  #     belong to a `git worktree add` still in progress, which creates the directory before it
  #     registers it.
  #   * A registered worktree whose directory exists is reclaimed when the OS pid in its name is not a
  #     live process (`ps -p` finds none: the run was killed hard) and it is a minute old. Otherwise it
  #     belongs to a run still going, or to someone else, and is left alone.

  alias DebtCeiling.Git

  @dir "_build/debt_ceiling/worktrees"
  @leftover_age_seconds 60

  @doc false
  # Checks out `sha` and calls `fun` with the checkout's counterpart of `root` (`root` may be a
  # subdirectory of its repository; the checkout holds the whole repository). Returns what `fun`
  # returns, or `{:error, message}` without calling `fun` when the checkout cannot be made. When the
  # checkout cannot be removed afterwards, `on_cleanup_error:` (default: ignore) is called with a message
  # and the result is still returned.
  @spec with_checkout(Path.t(), String.t(), (Path.t() -> result), keyword()) ::
          result | {:error, String.t()}
        when result: term()
  def with_checkout(root, sha, fun, opts \\ []) do
    with :ok <- check_sha(sha) do
      checkout(root, sha, fun, Keyword.get(opts, :on_cleanup_error, fn _ -> :ok end))
    end
  end

  @doc false
  # Whether `checkout` (the path `with_checkout/4` gave for `root`) still holds `sha` with no tracked
  # file changed: a source may have edited, moved or deleted it while it ran.
  @spec unchanged?(Path.t(), Path.t(), String.t()) :: boolean()
  def unchanged?(root, checkout, sha) do
    with {:ok, prefix} <- Git.prefix(root),
         top = String.replace_suffix(checkout, "/" <> String.trim_trailing(prefix, "/"), ""),
         # Without its `.git` file the directory would be read as part of the main worktree.
         true <- File.regular?(Path.join(top, ".git")),
         {:ok, ^sha} <- Git.checkout_head(top),
         {:ok, ""} <- Git.checkout_status(top) do
      true
    else
      _ -> false
    end
  end

  defp checkout(root, sha, fun, on_cleanup_error) do
    rel = "#{@dir}/#{sha}-#{System.pid()}-#{System.unique_integer([:positive])}"
    path = Path.join(root, rel)

    with {:ok, prefix} <- Git.prefix(root),
         :ok <- mkdir(root),
         :ok <- clear_leftovers(root),
         {:ok, _} <- Git.worktree_add(root, path, sha) do
      try do
        fun.(Path.join(path, prefix))
      after
        case Git.worktree_remove(root, path) do
          {:ok, _} ->
            :ok

          {:error, message} ->
            on_cleanup_error.("could not remove the base worktree #{rel}: #{message}")
        end
      end
    end
  end

  defp check_sha(sha) do
    if is_binary(sha) and sha =~ ~r/\A[0-9a-f]{7,64}\z/,
      do: :ok,
      else: {:error, "not a commit sha: #{inspect(sha)}"}
  end

  defp mkdir(root) do
    case File.mkdir_p(Path.join(root, @dir)) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not create #{@dir}: #{:file.format_error(reason)}"}
    end
  end

  # Best effort: a leftover that cannot be cleared does not stop the checkout. The directory is listed
  # before the registered worktrees, so a directory seen there and registered by a run in progress is
  # known to be registered (see the module comment for the window before registration).
  defp clear_leftovers(root) do
    dir = Path.join(root, @dir)

    with {:ok, names} <- File.ls(dir),
         {:ok, real_dir} <- real_path(dir),
         {:ok, registered} <- Git.worktree_list(root) do
      ours = for path <- registered, Path.dirname(path) == real_dir, do: Path.basename(path)

      for name <- ours,
          not File.exists?(Path.join(dir, name)),
          do: forget(root, Path.join(real_dir, name))

      for name <- ours,
          dead_run?(name),
          old?(Path.join(dir, name)),
          do: reclaim(root, Path.join(dir, name), Path.join(real_dir, name))

      for name <- names,
          name not in ours,
          old?(Path.join(dir, name)),
          do: File.rm_rf(Path.join(dir, name))
    end

    :ok
  end

  # A checkout named by a run whose OS process is gone. A name without a pid is not ours to judge.
  defp dead_run?(name) do
    case Regex.run(~r/\A[0-9a-f]+-(\d+)-\d+\z/, name) do
      [_, pid] -> pid != System.pid() and not alive?(pid)
      nil -> false
    end
  end

  # `ps -p` finds a process whoever owns it (`kill -0` fails on another user's). Only a clean "no such
  # process" (exit 1, no output) counts as dead; a missing `ps` or any other failure counts as alive.
  defp alive?(pid) do
    case System.find_executable("ps") do
      nil ->
        true

      ps ->
        case System.cmd(ps, ["-p", pid, "-o", "pid="], stderr_to_stdout: true) do
          {"", 1} -> false
          _ -> true
        end
    end
  rescue
    _ in [ErlangError, ArgumentError] -> true
  end

  # `git worktree remove --force` refuses a locked worktree, so the files go first and the entry is then
  # forgotten as a stale one.
  defp reclaim(root, path, real_path) do
    with {:error, _} <- Git.worktree_remove(root, real_path) do
      _ = File.rm_rf(path)
      forget(root, real_path)
    end
  end

  defp forget(root, path) do
    with {:error, _} <- Git.worktree_remove(root, path),
         {:ok, common} <- Git.common_dir(root),
         {:ok, admins} <- File.ls(Path.join(common, "worktrees")) do
      for admin <- admins,
          admin_dir = Path.join([common, "worktrees", admin]),
          {:ok, gitdir} <- [File.read(Path.join(admin_dir, "gitdir"))],
          String.trim(gitdir) == Path.join(path, ".git"),
          do: File.rm_rf(admin_dir)
    end
  end

  defp old?(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime < System.os_time(:second) - @leftover_age_seconds
      {:error, _} -> false
    end
  end

  # The directory's path with symbolic links resolved, as git records worktree paths.
  defp real_path(dir) do
    case System.cmd("sh", ["-c", ~s(cd -P -- "$1" && pwd -P), "sh", dir], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim_trailing(out, "\n")}
      {out, _} -> {:error, out}
    end
  rescue
    error in [ErlangError, ArgumentError] -> {:error, Exception.message(error)}
  end
end
