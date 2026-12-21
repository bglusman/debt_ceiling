defmodule DebtCeiling.WorktreeTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Worktree
  alias DebtCeiling.Test.GitRepo

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    GitRepo.write(repo, ".gitignore", "/_build/\n")
    GitRepo.write(repo, "a.txt", "base\n")
    base = GitRepo.commit(repo, "base")
    GitRepo.write(repo, "a.txt", "head\n")
    GitRepo.commit(repo, "head")
    %{repo: repo, base: base, path: Path.join(repo, "_build/debt_ceiling/worktrees/#{base}")}
  end

  defp worktrees(repo) do
    repo
    |> GitRepo.git(["worktree", "list", "--porcelain"])
    |> String.split("\n")
    |> Enum.count(&String.starts_with?(&1, "worktree "))
  end

  test "runs the function on a checkout of the commit and removes it afterwards",
       %{repo: repo, base: base, path: path} do
    result =
      Worktree.with_checkout(repo, base, fn checkout ->
        assert checkout == path
        assert worktrees(repo) == 2
        {:read, File.read!(Path.join(checkout, "a.txt"))}
      end)

    assert result == {:read, "base\n"}
    refute File.exists?(path)
    assert worktrees(repo) == 1
    assert File.read!(Path.join(repo, "a.txt")) == "head\n"
  end

  test "returns the function's result whatever it is, errors included",
       %{repo: repo, base: base} do
    assert Worktree.with_checkout(repo, base, fn _ -> {:error, "from fun"} end) ==
             {:error, "from fun"}
  end

  test "removes the checkout when the function raises", %{repo: repo, base: base, path: path} do
    assert_raise RuntimeError, "boom", fn ->
      Worktree.with_checkout(repo, base, fn _ -> raise "boom" end)
    end

    refute File.exists?(path)
    assert worktrees(repo) == 1
  end

  test "prunes a crashed earlier run's stale worktree entry", %{
    repo: repo,
    base: base,
    path: path
  } do
    GitRepo.git(repo, ["worktree", "add", "--detach", path, base])
    File.rm_rf!(path)
    assert worktrees(repo) == 2

    assert Worktree.with_checkout(repo, base, &File.read!(Path.join(&1, "a.txt"))) == "base\n"
    assert worktrees(repo) == 1
  end

  test "replaces a crashed earlier run's leftover checkout", %{repo: repo, base: base, path: path} do
    GitRepo.git(repo, ["worktree", "add", "--detach", path, base])
    File.write!(Path.join(path, "a.txt"), "edited by a crashed run\n")

    assert Worktree.with_checkout(repo, base, &File.read!(Path.join(&1, "a.txt"))) == "base\n"
    refute File.exists?(path)
    assert worktrees(repo) == 1
  end

  test "replaces a leftover directory git does not know", %{repo: repo, base: base, path: path} do
    File.mkdir_p!(path)
    File.write!(Path.join(path, "junk"), "junk")

    assert Worktree.with_checkout(repo, base, &File.ls!/1) |> Enum.sort() == [
             ".git",
             ".gitignore",
             "a.txt"
           ]

    refute File.exists?(path)
  end

  test "a commit git cannot check out is an error and the function is not called",
       %{repo: repo} do
    missing = String.duplicate("d", 40)

    assert {:error, message} =
             Worktree.with_checkout(repo, missing, fn _ -> flunk("called") end)

    assert message =~ "git -c core.hooksPath=/dev/null worktree add --detach"
    assert message =~ missing
    assert worktrees(repo) == 1
  end

  test "something other than a commit sha is refused", %{repo: repo} do
    for sha <- ["main", "../../x", "", "-x", :atom] do
      assert {:error, message} = Worktree.with_checkout(repo, sha, fn _ -> flunk("called") end)
      assert message == "not a commit sha: #{inspect(sha)}"
    end
  end

  test "a directory that is not in a git repository is an error" do
    dir =
      Path.join(System.tmp_dir!(), "debt_ceiling_no_repo_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    assert {:error, message} =
             Worktree.with_checkout(dir, String.duplicate("a", 40), fn _ -> flunk("called") end)

    assert message =~ "git rev-parse --show-prefix failed"
  end

  test "a project in a subdirectory gets its own directory in the checkout", %{repo: repo} do
    project = Path.join(repo, "sub")
    GitRepo.write(project, "b.txt", "sub base\n")
    base = GitRepo.commit(repo, "sub base")
    GitRepo.write(project, "b.txt", "sub head\n")
    GitRepo.commit(repo, "sub head")
    worktree = Path.join(project, "_build/debt_ceiling/worktrees/#{base}")

    assert Worktree.with_checkout(project, base, fn checkout ->
             assert checkout == Path.join(worktree, "sub")
             File.read!(Path.join(checkout, "b.txt"))
           end) == "sub base\n"

    refute File.exists?(worktree)
  end

  test "the user's post-checkout hook does not run", %{repo: repo, base: base, path: path} do
    hooks = Path.join(repo, "hooks")
    marker = Path.join(repo, "hook_ran")
    File.mkdir_p!(hooks)
    File.write!(Path.join(hooks, "post-checkout"), "#!/bin/sh\ntouch '#{marker}'\n")
    File.chmod!(Path.join(hooks, "post-checkout"), 0o755)
    GitRepo.git(repo, ["config", "core.hooksPath", hooks])

    # The hook fires for a plain `git worktree add`, so the check below is not vacuous.
    {_, 0} =
      System.cmd("git", ["-C", repo, "worktree", "add", "--detach", path, base],
        stderr_to_stdout: true
      )

    assert File.exists?(marker)

    {_, 0} =
      System.cmd("git", ["-C", repo, "worktree", "remove", "--force", path],
        stderr_to_stdout: true
      )

    File.rm!(marker)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    refute File.exists?(marker)
  end

  test "a checkout that cannot be removed is reported, and the result still returned",
       %{repo: repo, base: base, path: path} do
    parent = self()

    result =
      Worktree.with_checkout(
        repo,
        base,
        fn checkout ->
          GitRepo.git(repo, ["worktree", "lock", checkout])
          :done
        end,
        on_cleanup_error: &send(parent, {:cleanup_error, &1})
      )

    assert result == :done
    assert_received {:cleanup_error, message}
    assert message =~ "could not remove the base worktree _build/debt_ceiling/worktrees/#{base}: "
    assert message =~ "locked"
    assert File.exists?(path)
  end

  test "a leftover locked checkout is an error", %{repo: repo, base: base, path: path} do
    GitRepo.git(repo, ["worktree", "add", "--detach", path, base])
    GitRepo.git(repo, ["worktree", "lock", path])

    assert {:error, message} = Worktree.with_checkout(repo, base, fn _ -> flunk("called") end)
    assert message =~ "worktree add"
  end
end
