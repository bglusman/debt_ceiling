defmodule DebtCeiling.Worktree do
  @moduledoc false
  # A temporary checkout of a commit, for running sources on the base side of a ledger rule.
  #
  # The checkout is a `git worktree` at `<root>/_build/debt_ceiling/worktrees/<sha>`, made with hooks off
  # and removed when the function returns or raises. A crashed earlier run can leave its worktree
  # registered, or its directory behind: both are cleared before the checkout is made. Two runs on the
  # same project and commit at the same time would share that path; that is not supported.

  alias DebtCeiling.Git

  @dir "_build/debt_ceiling/worktrees"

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

  defp checkout(root, sha, fun, on_cleanup_error) do
    rel = "#{@dir}/#{sha}"
    path = Path.join(root, rel)

    with {:ok, prefix} <- Git.prefix(root),
         {:ok, _} <- Git.worktree_prune(root),
         :ok <- clear_leftover(root, path),
         :ok <- mkdir(root),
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

  # A directory left at the path by a crashed run: its worktree (if git knows it) and the files go.
  defp clear_leftover(root, path) do
    if File.exists?(path) do
      _ = Git.worktree_remove(root, path)
      _ = File.rm_rf(path)

      with {:ok, _} <- Git.worktree_prune(root), do: :ok
    else
      :ok
    end
  end

  defp mkdir(root) do
    case File.mkdir_p(Path.join(root, @dir)) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not create #{@dir}: #{:file.format_error(reason)}"}
    end
  end
end
