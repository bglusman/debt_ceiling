defmodule DebtCeiling.Test.GitRepo do
  @moduledoc """
  Throwaway git repositories for tests (test-only helper).

  Every repo lives under `System.tmp_dir!/0`, at its resolved path (no symlinks). Remove it when the
  test ends:

      setup do
        repo = DebtCeiling.Test.GitRepo.new()
        on_exit(fn -> DebtCeiling.Test.GitRepo.cleanup(repo) end)
        %{repo: repo}
      end

  Every git call ignores the machine's global and system config and hooks,
  and clears the `GIT_*` variables that would redirect it to another
  repository. A failing git call raises with the arguments and its output.
  """

  @cleared_env ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                  GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL)

  @doc """
  Creates a repository on branch `main` with its own identity and no signing; returns its path. It has
  an empty `lib`, the default path that every rule must find.
  """
  @spec new() :: Path.t()
  def new do
    path =
      Path.join(
        Path.expand(System.tmp_dir!()),
        "debt_ceiling_repo_#{System.unique_integer([:positive])}_#{Base.encode16(:crypto.strong_rand_bytes(4))}"
      )

    File.mkdir_p!(path)
    # The resolved path: a macOS temp dir is a symlink (`/var` -> `/private/var`), and git reports
    # worktree paths resolved. `pwd -P` runs in a child process, so the VM's working directory (shared
    # by async tests) never changes.
    {resolved, 0} = System.cmd("pwd", ["-P"], cd: path)
    path = String.trim_trailing(resolved, "\n")

    try do
      git(path, ["init", "-q", "-b", "main"])
      git(path, ["config", "user.name", "Debt Ceiling Test"])
      git(path, ["config", "user.email", "test@example.com"])
      git(path, ["config", "commit.gpgsign", "false"])
      File.mkdir_p!(Path.join(path, "lib"))
      path
    rescue
      error ->
        cleanup(path)
        reraise error, __STACKTRACE__
    end
  end

  @doc "Deletes the repository directory."
  @spec cleanup(Path.t()) :: :ok
  def cleanup(path) do
    File.rm_rf!(path)
    :ok
  end

  @doc "Writes `content` to `rel` inside the repo, creating directories."
  @spec write(Path.t(), Path.t(), iodata()) :: :ok
  def write(path, rel, content) do
    full = Path.join(path, rel)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, content)
  end

  @doc "Stages everything in the throwaway repo, records a commit, and returns the full sha."
  @spec commit(Path.t(), String.t()) :: String.t()
  def commit(path, message) do
    git(path, ["add", "-A"])
    git(path, ["commit", "-q", "-m", message])
    git(path, ["rev-parse", "HEAD"])
  end

  @doc "Creates branch `name` at HEAD and switches to it."
  @spec branch(Path.t(), String.t()) :: :ok
  def branch(path, name) do
    git(path, ["checkout", "-q", "-b", name])
    :ok
  end

  @doc "Switches to `ref`."
  @spec checkout(Path.t(), String.t()) :: :ok
  def checkout(path, ref) do
    git(path, ["checkout", "-q", ref])
    :ok
  end

  @doc """
  Merges `ref` into the current branch with a merge commit and returns its sha.

  The current branch is the first parent, as in GitHub's merge ref.
  """
  @spec merge_no_ff(Path.t(), String.t()) :: String.t()
  def merge_no_ff(path, ref) do
    git(path, ["merge", "-q", "--no-ff", "-m", "Merge #{ref}", ref])
    git(path, ["rev-parse", "HEAD"])
  end

  @doc "Runs git in the repo and returns trimmed output; raises on a non-zero exit."
  @spec git(Path.t(), [String.t()]) :: String.t()
  def git(path, args) do
    full_args = ["-c", "core.hooksPath=/dev/null" | args]

    env =
      Enum.map(@cleared_env, &{&1, nil}) ++
        [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

    case System.cmd("git", full_args, cd: path, env: env, stderr_to_stdout: true) do
      {output, 0} ->
        String.trim(output)

      {output, status} ->
        raise "git #{Enum.join(args, " ")} failed in #{path} (exit #{status}): #{String.trim(output)}"
    end
  end
end
