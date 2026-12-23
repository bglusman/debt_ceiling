defmodule DebtCeiling.Git do
  @moduledoc false
  # Thin wrappers over the git CLI. Every function returns `{:error, message}`
  # (naming the command and git's output) instead of raising when git fails.
  #
  # If git is not on the `PATH`, set the executable (a name or a path):
  #
  #     config :debt_ceiling, git_executable: "/opt/bin/git"
  #
  # File reads discard git's stderr through a POSIX `sh`, so a POSIX `sh` is
  # required (Windows is not supported in 0.1).

  @type sha :: String.t()

  @cleared_env [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}]

  @spec rev_parse(Path.t(), String.t()) :: {:ok, sha} | {:error, String.t()}
  def rev_parse(root, ref) do
    case resolve_ref(root, ref) do
      {:error, :unknown_ref} -> {:error, "Unknown git ref #{inspect(ref)}."}
      other -> other
    end
  end

  @doc false
  # Like `rev_parse/2`, but an unknown ref is the distinguishable `:unknown_ref`.
  @spec resolve_ref(Path.t(), String.t()) :: {:ok, sha} | {:error, :unknown_ref | String.t()}
  def resolve_ref(root, ref) do
    with :ok <- check_ref(ref) do
      case run(root, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"]) do
        {:ok, sha} -> {:ok, sha}
        {:error, {1, _}} -> {:error, :unknown_ref}
        {:error, other} -> {:error, message(["rev-parse", ref], other)}
      end
    end
  end

  @spec parents(Path.t(), String.t()) :: {:ok, [sha]} | {:error, String.t()}
  def parents(root, sha) do
    with :ok <- check_ref(sha),
         {:ok, out} <- run_msg(root, ["rev-list", "--parents", "-n", "1", sha]) do
      {:ok, out |> String.split() |> Enum.drop(1)}
    end
  end

  @spec merge_base(Path.t(), String.t(), String.t()) :: {:ok, sha} | {:error, String.t()}
  def merge_base(root, a, b) do
    with :ok <- check_ref(a), :ok <- check_ref(b) do
      run_msg(root, ["merge-base", a, b])
    end
  end

  @spec show(Path.t(), String.t(), String.t()) ::
          {:ok, String.t()} | :missing | {:error, String.t()}
  def show(root, sha, rel_path) do
    with :ok <- check_ref(sha),
         {:ok, listing} <- run_msg(root, ["ls-tree", sha, "--", rel_path]) do
      case String.split(listing, " ", parts: 3) do
        [""] -> :missing
        # `./` makes git resolve the path from `root`, as `ls-tree` above does, not from the top level.
        [_mode, "blob" | _] -> raw(root, ["cat-file", "blob", "#{sha}:./#{rel_path}"])
        _ -> {:error, "#{rel_path} at #{sha} is not a file"}
      end
    end
  end

  @doc """
  The immediate subdirectories of `dir` at commit `sha`, sorted. `dir` and the result are relative to
  `root`, which may be a subdirectory of the repository.
  `{:ok, []}` when `dir` does not exist there or is not a directory.
  """
  @spec ls_dirs(Path.t(), String.t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def ls_dirs(root, sha, dir) do
    with :ok <- check_ref(sha),
         {:ok, out} <-
           raw(root, [
             "ls-tree",
             "-d",
             "--name-only",
             "-z",
             sha,
             "--",
             String.trim_trailing(dir, "/") <> "/"
           ]) do
      {:ok, out |> String.split("\0", trim: true) |> Enum.sort()}
    end
  end

  @spec changed_files(Path.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def changed_files(root, from_sha, to_ref) do
    with :ok <- check_ref(from_sha),
         :ok <- check_ref(to_ref),
         {:ok, out} <-
           raw(root, ["diff", "--name-only", "--relative", "-z", "-M", from_sha, to_ref]) do
      {:ok, String.split(out, "\0", trim: true)}
    end
  end

  @doc """
  The files that differ between `from_sha` and the working tree (staged or not, renames followed),
  plus untracked files git does not ignore, sorted and relative to `root`.
  """
  @spec working_tree_changes(Path.t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def working_tree_changes(root, from_sha) do
    with :ok <- check_ref(from_sha),
         {:ok, diff} <- raw(root, ["diff", "--name-only", "--relative", "-z", "-M", from_sha]),
         {:ok, untracked} <- raw(root, ["ls-files", "--others", "--exclude-standard", "-z"]) do
      {:ok,
       (String.split(diff, "\0", trim: true) ++ String.split(untracked, "\0", trim: true))
       |> Enum.uniq()
       |> Enum.sort()}
    end
  end

  @spec ancestor?(Path.t(), String.t(), String.t()) :: {:ok, boolean} | {:error, String.t()}
  def ancestor?(root, a, b) do
    with :ok <- check_ref(a), :ok <- check_ref(b) do
      case run(root, ["merge-base", "--is-ancestor", a, b]) do
        {:ok, _} -> {:ok, true}
        {:error, {1, _}} -> {:ok, false}
        {:error, other} -> {:error, message(["merge-base", "--is-ancestor", a, b], other)}
      end
    end
  end

  @spec tree(Path.t(), String.t()) :: {:ok, sha} | {:error, String.t()}
  def tree(root, sha) do
    with :ok <- check_ref(sha) do
      run_msg(root, ["rev-parse", "--verify", "--quiet", sha <> "^{tree}"])
    end
  end

  @doc """
  The path of `root` relative to the repository's top level, with a trailing `/` (`""` at the top
  level).
  """
  @spec prefix(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def prefix(root), do: run_msg(root, ["rev-parse", "--show-prefix"])

  @doc """
  The repository's common git directory (shared by all its worktrees), as an absolute path.
  """
  @spec common_dir(Path.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def common_dir(root) do
    with {:ok, dir} <- run_msg(root, ["rev-parse", "--git-common-dir"]),
         do: {:ok, Path.expand(dir, root)}
  end

  @doc """
  The paths of the repository's registered worktrees, the main one first, as git records them (with
  symbolic links resolved).
  """
  @spec worktree_list(Path.t()) :: {:ok, [Path.t()]} | {:error, String.t()}
  def worktree_list(root) do
    with {:ok, out} <- run_msg(root, ["worktree", "list", "--porcelain"]) do
      {:ok, for("worktree " <> path <- String.split(out, "\n"), do: path)}
    end
  end

  # `git worktree add` and `remove` run the user's hooks (post-checkout); these must not, so hooks are
  # turned off for these two commands only.
  @no_hooks ["-c", "core.hooksPath=/dev/null"]

  # A checkout runs the smudge filters, and Git LFS's downloads objects; the package makes no network
  # calls, so the commands on a base checkout turn the LFS filter off (the checkout holds LFS pointer
  # files, which is what the index records). With the filter off, a missing git-lfs cannot fail them
  # under `filter.lfs.required=true` either.
  @no_lfs [
    "-c",
    "filter.lfs.smudge=",
    "-c",
    "filter.lfs.clean=",
    "-c",
    "filter.lfs.process=",
    "-c",
    "filter.lfs.required=false"
  ]
  @no_lfs_env [env: [{"GIT_LFS_SKIP_SMUDGE", "1"}]]

  @doc """
  The commit HEAD points to in a base checkout at `root`. Runs no Git LFS filter.
  """
  @spec checkout_head(Path.t()) :: {:ok, sha} | {:error, String.t()}
  def checkout_head(root),
    do:
      run_msg(root, @no_lfs ++ ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], @no_lfs_env)

  @doc """
  `git status --porcelain --untracked-files=no` in a base checkout at `root`: empty when no tracked file
  differs from HEAD. Runs no Git LFS filter.
  """
  @spec checkout_status(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def checkout_status(root),
    do: run_msg(root, @no_lfs ++ ["status", "--porcelain", "--untracked-files=no"], @no_lfs_env)

  @doc """
  Checks out `sha` with a detached HEAD in a new worktree at `path`. Runs no hooks and no Git LFS
  filter (LFS files stay pointer files).
  """
  @spec worktree_add(Path.t(), Path.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def worktree_add(root, path, sha) do
    with :ok <- check_ref(sha) do
      run_msg(
        root,
        @no_hooks ++ @no_lfs ++ ["worktree", "add", "--detach", path, sha],
        @no_lfs_env
      )
    end
  end

  @doc "Removes the worktree at `path`, discarding changes made in it. Runs no hooks."
  @spec worktree_remove(Path.t(), Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def worktree_remove(root, path),
    do: run_msg(root, @no_hooks ++ ["worktree", "remove", "--force", path])

  defp check_ref("-" <> _ = ref), do: {:error, "Invalid git ref #{inspect(ref)}."}
  defp check_ref(_), do: :ok

  # Trimmed output, with failures turned into messages. `env:` adds environment variables.
  defp run_msg(root, args, opts \\ []) do
    case run(root, args, opts) do
      {:ok, out} -> {:ok, out}
      {:error, other} -> {:error, message(args, other)}
    end
  end

  # Untrimmed stdout, for file content.
  defp raw(root, args) do
    case exec(root, args, quiet: true) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {_, _}} -> run_msg(root, args)
      {:error, reason} -> {:error, message(args, reason)}
    end
  end

  defp run(root, args, opts \\ []) do
    case exec(root, args, [stderr_to_stdout: true] ++ opts) do
      {:ok, {out, 0}} -> {:ok, String.trim(out)}
      {:ok, {out, status}} -> {:error, {status, String.trim(out)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp exec(root, args, opts) do
    case System.find_executable(Application.get_env(:debt_ceiling, :git_executable, "git")) do
      nil ->
        {:error, :no_git}

      git ->
        {:ok, cmd(git, ["-C", root | args], opts)}
    end
  rescue
    error in [ErlangError, ArgumentError] -> {:error, {:exception, Exception.message(error)}}
  end

  # `quiet: true` keeps stdout clean and discards stderr (the caller reruns
  # through `run/2` to get git's text when the command fails).
  defp cmd(git, args, quiet: true) do
    System.cmd("sh", ["-c", ~s(exec "$@" 2>/dev/null), "sh", git | args], env: @cleared_env)
  end

  defp cmd(git, args, opts) do
    {env, opts} = Keyword.pop(opts, :env, [])
    System.cmd(git, args, [env: @cleared_env ++ env] ++ opts)
  end

  defp message(_args, :no_git), do: "git is not installed or not on the PATH."
  defp message(args, {:exception, text}), do: "git #{Enum.join(args, " ")} could not run: #{text}"

  defp message(args, {status, out}),
    do: "git #{Enum.join(args, " ")} failed (exit #{status}): #{out}"
end
