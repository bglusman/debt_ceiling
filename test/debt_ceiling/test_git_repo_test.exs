defmodule DebtCeiling.Test.GitRepoTest do
  # Not async: one test sets GIT_DIR in the VM environment.
  use ExUnit.Case, async: false

  alias DebtCeiling.Test.GitRepo

  setup do
    path = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(path) end)
    %{repo: path}
  end

  test "new/0 makes an empty repo on main with its own identity", %{repo: repo} do
    assert File.dir?(Path.join(repo, ".git"))
    assert GitRepo.git(repo, ["symbolic-ref", "--short", "HEAD"]) == "main"
    assert GitRepo.git(repo, ["config", "--local", "commit.gpgsign"]) == "false"
    assert GitRepo.git(repo, ["config", "--local", "user.email"]) != ""
    {tmp, 0} = System.cmd("pwd", ["-P"], cd: System.tmp_dir!())
    assert String.starts_with?(repo, String.trim_trailing(tmp, "\n") <> "/")
    # Resolved: no symlink anywhere in the path.
    assert {resolved, 0} = System.cmd("pwd", ["-P"], cd: repo)
    assert String.trim_trailing(resolved, "\n") == repo
  end

  test "new/0 returns distinct repos" do
    first = GitRepo.new()
    second = GitRepo.new()
    on_exit(fn -> Enum.each([first, second], &GitRepo.cleanup/1) end)
    assert first != second
  end

  test "write/3 creates nested directories", %{repo: repo} do
    assert :ok = GitRepo.write(repo, "lib/a/b.ex", "x = 1\n")
    assert File.read!(Path.join(repo, "lib/a/b.ex")) == "x = 1\n"
  end

  test "builds two commits on main, a branch, and a merge with main as first parent", %{
    repo: repo
  } do
    GitRepo.write(repo, "a.txt", "1\n")
    first = GitRepo.commit(repo, "first")
    GitRepo.write(repo, "a.txt", "2\n")
    main_tip = GitRepo.commit(repo, "second")

    assert String.match?(first, ~r/\A[0-9a-f]{40}\z/)
    assert GitRepo.git(repo, ["rev-parse", "main"]) == main_tip

    GitRepo.branch(repo, "feature")
    assert GitRepo.git(repo, ["symbolic-ref", "--short", "HEAD"]) == "feature"
    GitRepo.write(repo, "b.txt", "feature\n")
    feature_tip = GitRepo.commit(repo, "on feature")

    GitRepo.checkout(repo, "main")
    merge = GitRepo.merge_no_ff(repo, "feature")

    assert GitRepo.git(repo, ["rev-parse", "HEAD"]) == merge

    assert GitRepo.git(repo, ["rev-list", "--parents", "-n", "1", merge]) ==
             "#{merge} #{main_tip} #{feature_tip}"

    assert File.exists?(Path.join(repo, "b.txt"))
    assert GitRepo.git(repo, ["rev-list", "--count", "main"]) == "4"
  end

  test "commit/2 stages deletions too", %{repo: repo} do
    GitRepo.write(repo, "a.txt", "1\n")
    GitRepo.commit(repo, "add")
    File.rm!(Path.join(repo, "a.txt"))
    GitRepo.commit(repo, "remove")
    assert GitRepo.git(repo, ["ls-files"]) == ""
  end

  test "an ambient GIT_DIR does not redirect the repo's git calls", %{repo: repo} do
    other = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(other) end)

    System.put_env("GIT_DIR", Path.join(other, ".git"))
    on_exit(fn -> System.delete_env("GIT_DIR") end)

    GitRepo.write(repo, "a.txt", "1\n")
    sha = GitRepo.commit(repo, "isolated")
    assert GitRepo.git(repo, ["rev-parse", "HEAD"]) == sha
    assert GitRepo.git(other, ["rev-list", "--all"]) == ""
  end

  test "a global config with a rejecting hook does not affect commits", %{repo: repo} do
    dir =
      Path.join(
        Path.expand(System.tmp_dir!()),
        "debt_ceiling_hooks_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    hooks = Path.join(dir, "hooks")
    File.mkdir_p!(hooks)
    on_exit(fn -> File.rm_rf!(dir) end)

    hook = Path.join(hooks, "pre-commit")
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)
    global = Path.join(dir, "gitconfig")
    File.write!(global, "[core]\n\thooksPath = #{hooks}\n")

    previous = System.get_env("GIT_CONFIG_GLOBAL")
    System.put_env("GIT_CONFIG_GLOBAL", global)

    on_exit(fn ->
      if previous,
        do: System.put_env("GIT_CONFIG_GLOBAL", previous),
        else: System.delete_env("GIT_CONFIG_GLOBAL")
    end)

    GitRepo.write(repo, "a.txt", "1\n")
    sha = GitRepo.commit(repo, "hook ignored")
    assert GitRepo.git(repo, ["rev-parse", "HEAD"]) == sha
  end

  test "a failing git call raises with the arguments and output", %{repo: repo} do
    error = assert_raise RuntimeError, fn -> GitRepo.checkout(repo, "no-such-ref") end
    assert error.message =~ "checkout"
    assert error.message =~ "no-such-ref"
  end

  test "cleanup/1 removes the repo", %{repo: repo} do
    assert :ok = GitRepo.cleanup(repo)
    refute File.exists?(repo)
  end
end
