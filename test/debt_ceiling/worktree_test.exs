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
    %{repo: repo, base: base, dir: Path.join(repo, "_build/debt_ceiling/worktrees")}
  end

  # The paths of the registered worktrees, the main one first.
  defp worktrees(repo) do
    repo
    |> GitRepo.git(["worktree", "list", "--porcelain"])
    |> String.split("\n")
    |> Enum.flat_map(fn
      "worktree " <> path -> [path]
      _ -> []
    end)
  end

  defp stale_entry(repo, path, base) do
    GitRepo.git(repo, ["worktree", "add", "--detach", path, base])
    File.rm_rf!(path)
  end

  defp make_old(path), do: File.touch!(path, System.os_time(:second) - 3600)

  test "runs the function on a checkout of the commit and removes it afterwards",
       %{repo: repo, base: base, dir: dir} do
    result =
      Worktree.with_checkout(repo, base, fn checkout ->
        assert Path.dirname(checkout) == dir
        assert Path.basename(checkout) =~ ~r/\A#{base}-#{System.pid()}-\d+\z/
        assert [_main, ^checkout] = worktrees(repo)
        {:read, File.read!(Path.join(checkout, "a.txt"))}
      end)

    assert result == {:read, "base\n"}
    assert File.ls!(dir) == []
    assert [^repo] = worktrees(repo)
    assert File.read!(Path.join(repo, "a.txt")) == "head\n"
  end

  test "returns the function's result whatever it is, errors included",
       %{repo: repo, base: base} do
    assert Worktree.with_checkout(repo, base, fn _ -> {:error, "from fun"} end) ==
             {:error, "from fun"}
  end

  test "removes the checkout when the function raises, throws or exits",
       %{repo: repo, base: base, dir: dir} do
    assert_raise RuntimeError, "boom", fn ->
      Worktree.with_checkout(repo, base, fn _ -> raise "boom" end)
    end

    assert catch_throw(Worktree.with_checkout(repo, base, fn _ -> throw(:thrown) end)) == :thrown
    assert catch_exit(Worktree.with_checkout(repo, base, fn _ -> exit(:exited) end)) == :exited

    assert File.ls!(dir) == []
    assert [^repo] = worktrees(repo)
  end

  test "two checkouts of the same commit at once do not disturb each other",
       %{repo: repo, base: base} do
    Worktree.with_checkout(repo, base, fn outer ->
      inner_path =
        Worktree.with_checkout(repo, base, fn inner ->
          assert inner != outer
          assert File.read!(Path.join(inner, "a.txt")) == "base\n"
          inner
        end)

      refute File.exists?(inner_path)
      assert File.read!(Path.join(outer, "a.txt")) == "base\n"
      assert Worktree.unchanged?(repo, outer, base)
    end)

    assert [^repo] = worktrees(repo)
  end

  test "forgets our own stale entries and leaves a user's stale entry elsewhere",
       %{repo: repo, base: base, dir: dir} do
    ours = Path.join(dir, "#{base}-1-1")
    users = Path.join(repo, "my-worktree")
    stale_entry(repo, ours, base)
    stale_entry(repo, users, base)
    assert length(worktrees(repo)) == 3

    assert Worktree.with_checkout(repo, base, &File.read!(Path.join(&1, "a.txt"))) == "base\n"
    assert worktrees(repo) == [repo, users]
  end

  test "forgets our own stale entry that git will not remove (locked)",
       %{repo: repo, base: base, dir: dir} do
    ours = Path.join(dir, "#{base}-1-1")
    GitRepo.git(repo, ["worktree", "add", "--detach", ours, base])
    GitRepo.git(repo, ["worktree", "lock", ours])
    File.rm_rf!(ours)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    assert [^repo] = worktrees(repo)
  end

  test "leaves a live run's checkout alone, locked or not", %{repo: repo, base: base, dir: dir} do
    # This test's own OS process is alive, so these are a live run's checkouts.
    other = Path.join(dir, "#{base}-#{System.pid()}-1")
    locked = Path.join(dir, "#{base}-#{System.pid()}-2")
    GitRepo.git(repo, ["worktree", "add", "--detach", other, base])
    GitRepo.git(repo, ["worktree", "add", "--detach", locked, base])
    GitRepo.git(repo, ["worktree", "lock", locked])
    make_old(other)
    make_old(locked)

    assert Worktree.with_checkout(repo, base, &File.read!(Path.join(&1, "a.txt"))) == "base\n"
    assert File.read!(Path.join(other, "a.txt")) == "base\n"
    assert File.read!(Path.join(locked, "a.txt")) == "base\n"
    assert worktrees(repo) == [repo, other, locked]
  end

  test "reclaims an old checkout of a dead run, locked or not, but not a young one",
       %{repo: repo, base: base, dir: dir} do
    dead = dead_pid()
    old = Path.join(dir, "#{base}-#{dead}-1")
    old_locked = Path.join(dir, "#{base}-#{dead}-2")
    young = Path.join(dir, "#{base}-#{dead}-3")

    for path <- [old, old_locked, young],
        do: GitRepo.git(repo, ["worktree", "add", "--detach", path, base])

    GitRepo.git(repo, ["worktree", "lock", old_locked])
    make_old(old)
    make_old(old_locked)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    assert worktrees(repo) == [repo, young]
    assert File.ls!(dir) == [Path.basename(young)]
  end

  # The pid of an OS process that has exited.
  defp dead_pid do
    {pid, 0} = System.cmd("sh", ["-c", "echo $$"])
    pid = String.trim(pid)
    assert {"", 1} = System.cmd("ps", ["-p", pid, "-o", "pid="])
    pid
  end

  test "keeps an old checkout of a live process that is not ours", %{
    repo: repo,
    base: base,
    dir: dir
  } do
    # pid 1 always exists and is never this test's process (`kill -0` would fail on it: not permitted).
    init = Path.join(dir, "#{base}-1-1")
    GitRepo.git(repo, ["worktree", "add", "--detach", init, base])
    make_old(init)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    assert worktrees(repo) == [repo, init]
    assert File.read!(Path.join(init, "a.txt")) == "base\n"
  end

  test "removes an old directory git does not know, but not a young one",
       %{repo: repo, base: base, dir: dir} do
    old = Path.join(dir, "old")
    young = Path.join(dir, "young")
    File.mkdir_p!(old)
    File.write!(Path.join(old, "junk"), "junk")
    make_old(old)
    File.mkdir_p!(young)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    assert File.ls!(dir) == ["young"]
  end

  test "a commit git cannot check out is an error and the function is not called",
       %{repo: repo, dir: dir} do
    missing = String.duplicate("d", 40)

    assert {:error, message} =
             Worktree.with_checkout(repo, missing, fn _ -> flunk("called") end)

    assert message =~ "worktree add --detach"
    assert message =~ missing
    assert [^repo] = worktrees(repo)
    assert File.ls!(dir) == []
  end

  test "something other than a commit sha is refused", %{repo: repo} do
    for sha <- ["main", "../../x", "", "-x", :atom] do
      assert {:error, message} = Worktree.with_checkout(repo, sha, fn _ -> flunk("called") end)
      assert message == "not a commit sha: #{inspect(sha)}"
    end
  end

  test "a directory that is not in a git repository is an error" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "debt_ceiling_no_repo_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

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
    dir = Path.join(project, "_build/debt_ceiling/worktrees")

    assert Worktree.with_checkout(project, base, fn checkout ->
             assert Path.basename(checkout) == "sub"
             assert Path.dirname(Path.dirname(checkout)) == dir
             assert Worktree.unchanged?(project, checkout, base)
             File.read!(Path.join(checkout, "b.txt"))
           end) == "sub base\n"

    assert File.ls!(dir) == []
  end

  test "the user's post-checkout hook does not run", %{repo: repo, base: base} do
    hooks = Path.join(repo, "hooks")
    marker = Path.join(repo, "hook_ran")
    path = Path.join(repo, "plain")
    File.mkdir_p!(hooks)
    File.write!(Path.join(hooks, "post-checkout"), "#!/bin/sh\ntouch '#{marker}'\n")
    File.chmod!(Path.join(hooks, "post-checkout"), 0o755)
    GitRepo.git(repo, ["config", "core.hooksPath", hooks])

    # The hook fires for a plain `git worktree add`, so the check below is not vacuous.
    plain_add_and_remove(repo, path, base)
    assert File.exists?(marker)
    File.rm!(marker)

    assert Worktree.with_checkout(repo, base, fn _ -> :ok end) == :ok
    refute File.exists?(marker)
  end

  test "the LFS smudge filter does not run", %{repo: repo} do
    marker = Path.join(repo, "smudge_ran")
    GitRepo.git(repo, ["config", "filter.lfs.smudge", "sh -c 'touch \"#{marker}\"; cat'"])
    GitRepo.git(repo, ["config", "filter.lfs.clean", "cat"])
    GitRepo.git(repo, ["config", "filter.lfs.required", "true"])
    GitRepo.write(repo, ".gitattributes", "*.bin filter=lfs\n")
    GitRepo.write(repo, "big.bin", "pointer\n")
    base = GitRepo.commit(repo, "lfs file")

    # The filter runs on a plain `git worktree add`, so the check below is not vacuous.
    plain_add_and_remove(repo, Path.join(repo, "plain"), base)
    assert File.exists?(marker)
    File.rm!(marker)

    assert Worktree.with_checkout(repo, base, &File.read!(Path.join(&1, "big.bin"))) ==
             "pointer\n"

    refute File.exists?(marker)
  end

  # Plain git with only the repository's own config: hooks and filters on.
  defp plain_add_and_remove(repo, path, base) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

    for args <- [
          ["worktree", "add", "--detach", path, base],
          ["worktree", "remove", "--force", path]
        ] do
      {_, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true, env: env)
    end
  end

  test "a checkout that cannot be removed is reported, and the result still returned",
       %{repo: repo, base: base} do
    parent = self()

    result =
      Worktree.with_checkout(
        repo,
        base,
        fn checkout ->
          GitRepo.git(repo, ["worktree", "lock", checkout])
          {:done, checkout}
        end,
        on_cleanup_error: &send(parent, {:cleanup_error, &1})
      )

    assert {:done, checkout} = result
    assert_received {:cleanup_error, message}

    assert message =~
             "could not remove the base worktree _build/debt_ceiling/worktrees/#{Path.basename(checkout)}: "

    assert message =~ "locked"
    assert File.exists?(checkout)
  end

  describe "unchanged?/3" do
    test "runs no Git LFS filter, which a missing git-lfs would fail", %{repo: repo} do
      GitRepo.git(repo, ["config", "filter.lfs.clean", "cat"])
      GitRepo.git(repo, ["config", "filter.lfs.smudge", "cat"])
      GitRepo.git(repo, ["config", "filter.lfs.required", "true"])
      GitRepo.write(repo, ".gitattributes", "*.bin filter=lfs\n")
      GitRepo.write(repo, "big.bin", "pointer\n")
      base = GitRepo.commit(repo, "lfs file")

      for key <- ["clean", "smudge", "process"],
          do: GitRepo.git(repo, ["config", "filter.lfs.#{key}", "debt-ceiling-no-such-git-lfs"])

      assert Worktree.with_checkout(repo, base, fn checkout ->
               # A new mtime makes status read the file again, through the clean filter if it runs.
               File.touch!(Path.join(checkout, "big.bin"), System.os_time(:second) - 100)
               Worktree.unchanged?(repo, checkout, base)
             end)
    end

    test "is true for an untouched checkout, untracked files included",
         %{repo: repo, base: base} do
      assert Worktree.with_checkout(repo, base, fn checkout ->
               File.write!(Path.join(checkout, "untracked.txt"), "x")
               Worktree.unchanged?(repo, checkout, base)
             end)
    end

    test "is false when a tracked file changed, HEAD moved or the checkout is gone",
         %{repo: repo, base: base} do
      damage = [
        fn checkout -> File.write!(Path.join(checkout, "a.txt"), "edited\n") end,
        fn checkout -> GitRepo.git(checkout, ["checkout", "-q", "--detach", "main"]) end,
        fn checkout -> File.rm!(Path.join(checkout, ".git")) end
      ]

      for damage <- damage do
        refute Worktree.with_checkout(repo, base, fn checkout ->
                 damage.(checkout)
                 Worktree.unchanged?(repo, checkout, base)
               end)
      end

      refute Worktree.unchanged?(repo, Path.join(repo, "_build/nowhere"), base)
    end
  end
end
