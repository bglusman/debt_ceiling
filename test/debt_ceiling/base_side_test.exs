defmodule DebtCeiling.BaseSideTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.BaseSide
  alias DebtCeiling.Git
  alias DebtCeiling.Test.GitRepo

  @no_base "Cannot find the merge base of main and HEAD; fetch more history (fetch-depth: 0) or check the ref."

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    GitRepo.write(repo, "a.txt", "one\n")
    base = GitRepo.commit(repo, "initial")
    %{repo: repo, base: base}
  end

  describe "resolve/2" do
    test "merge-ref mode picks the base branch tip", %{repo: repo} do
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "f.txt", "feature\n")
      GitRepo.commit(repo, "feature work")
      GitRepo.checkout(repo, "main")
      GitRepo.write(repo, "m.txt", "main\n")
      tip = GitRepo.commit(repo, "main moves")
      GitRepo.git(repo, ["checkout", "-q", "--detach", "main"])
      GitRepo.merge_no_ff(repo, "feature")

      assert {:ok, %{commit: ^tip, mode: :merge_ref, behind?: false}} =
               BaseSide.resolve(repo, "main")
    end

    test "branch mode picks the merge base and is behind once main moves", %{
      repo: repo,
      base: base
    } do
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "f.txt", "feature\n")
      GitRepo.commit(repo, "feature work")

      assert {:ok, %{commit: ^base, mode: :merge_base, behind?: false}} =
               BaseSide.resolve(repo, "main")

      GitRepo.checkout(repo, "main")
      GitRepo.write(repo, "m.txt", "main\n")
      GitRepo.commit(repo, "main moves")
      GitRepo.checkout(repo, "feature")

      assert {:ok, %{commit: ^base, mode: :merge_base, behind?: true}} =
               BaseSide.resolve(repo, "main")
    end

    test "a merge that is not onto the base tip is branch mode", %{repo: repo, base: base} do
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "f.txt", "feature\n")
      GitRepo.commit(repo, "feature work")
      GitRepo.checkout(repo, "main")
      GitRepo.write(repo, "m.txt", "main\n")
      GitRepo.commit(repo, "main moves")
      GitRepo.checkout(repo, "feature")
      GitRepo.merge_no_ff(repo, "main")
      GitRepo.checkout(repo, "main")
      GitRepo.write(repo, "m2.txt", "more\n")
      GitRepo.commit(repo, "main moves again")
      GitRepo.checkout(repo, "feature")

      assert {:ok, %{mode: :merge_base, behind?: true, commit: commit}} =
               BaseSide.resolve(repo, "main")

      refute commit == base
    end

    test "an unknown ref gives the merge-base error", %{repo: repo} do
      assert {:error, msg} = BaseSide.resolve(repo, "nope")

      assert msg ==
               "Cannot find the merge base of nope and HEAD; fetch more history (fetch-depth: 0) or check the ref."
    end

    test "unrelated histories give the merge-base error", %{repo: repo} do
      GitRepo.git(repo, ["checkout", "-q", "--orphan", "other"])
      GitRepo.git(repo, ["rm", "-rfq", "."])
      GitRepo.write(repo, "x.txt", "x\n")
      GitRepo.commit(repo, "unrelated root")

      assert {:error, @no_base} = BaseSide.resolve(repo, "main")
    end

    test "a path that is not a git repository is an error, not a raise" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "debt_ceiling_not_a_repo_#{System.pid()}_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      assert {:error, msg} = BaseSide.resolve(dir, "main")
      assert msg =~ "git"
      refute msg =~ "Cannot find the merge base"
    end
  end

  describe "resolve/2 edge cases" do
    test "an option-like ref passes the invalid-ref error through", %{repo: repo} do
      assert {:error, msg} = BaseSide.resolve(repo, "--help")
      assert msg =~ "Invalid git ref"
    end

    test "an octopus-merge HEAD is branch mode", %{repo: repo, base: base} do
      for name <- ["b1", "b2"] do
        GitRepo.checkout(repo, "main")
        GitRepo.branch(repo, name)
        GitRepo.write(repo, "#{name}.txt", name)
        GitRepo.commit(repo, name)
      end

      GitRepo.checkout(repo, "main")
      GitRepo.branch(repo, "octo")
      GitRepo.git(repo, ["merge", "-q", "--no-ff", "-m", "octopus", "b1", "b2"])
      {:ok, head} = Git.rev_parse(repo, "HEAD")
      assert {:ok, [_, _, _]} = Git.parents(repo, head)

      assert {:ok, %{commit: ^base, mode: :merge_base, behind?: false}} =
               BaseSide.resolve(repo, "main")
    end
  end

  describe "Git" do
    test "changed_files returns non-ASCII and space-padded names unquoted", %{
      repo: repo,
      base: base
    } do
      GitRepo.write(repo, "café.ex", String.duplicate("accent line\n", 20))
      GitRepo.write(repo, " lead.ex", String.duplicate("space line\n", 20))
      from = GitRepo.commit(repo, "add odd names")

      GitRepo.write(repo, "café.ex", String.duplicate("accent line\n", 20) <> "more\n")
      GitRepo.write(repo, " lead.ex", String.duplicate("space line\n", 20) <> "more\n")
      GitRepo.commit(repo, "edit odd names")
      assert {:ok, files} = Git.changed_files(repo, from, "HEAD")
      assert Enum.sort(files) == [" lead.ex", "café.ex"]

      GitRepo.git(repo, ["mv", "café.ex", "résumé.ex"])
      GitRepo.git(repo, ["mv", " lead.ex", " trail .ex"])
      GitRepo.commit(repo, "rename odd names")
      assert {:ok, renamed} = Git.changed_files(repo, from, "HEAD")
      assert Enum.sort(renamed) == [" trail .ex", "résumé.ex"]
      assert {:ok, [_ | _]} = Git.changed_files(repo, base, "HEAD")
    end

    test "ls_dirs lists the subdirectories of a directory at a commit", %{repo: repo, base: base} do
      GitRepo.write(repo, "apps/b/lib/b.ex", "b\n")
      GitRepo.write(repo, "apps/a app/lib/a.ex", "a\n")
      GitRepo.write(repo, "apps/file.txt", "not a dir\n")
      sha = GitRepo.commit(repo, "apps")

      assert Git.ls_dirs(repo, sha, "apps") == {:ok, ["apps/a app", "apps/b"]}
      assert Git.ls_dirs(repo, sha, "apps/b") == {:ok, ["apps/b/lib"]}
      assert Git.ls_dirs(repo, sha, "apps/file.txt") == {:ok, []}
      assert Git.ls_dirs(repo, base, "apps") == {:ok, []}
      assert {:error, _} = Git.ls_dirs(repo, "-x", "apps")
      assert {:error, _} = Git.ls_dirs(repo, String.duplicate("0", 40), "apps")
    end

    test "show, ls_dirs and changed_files resolve paths from a subdirectory root", %{repo: repo} do
      GitRepo.write(repo, "x.txt", "top\n")
      GitRepo.write(repo, "apps/top/lib/t.ex", "t\n")
      GitRepo.write(repo, "sub/x.txt", "sub\n")
      GitRepo.write(repo, "sub/apps/a/lib/a.ex", "a\n")
      from = GitRepo.commit(repo, "nested project")
      GitRepo.write(repo, "sub/y.txt", "y\n")
      GitRepo.write(repo, "outside.txt", "o\n")
      sha = GitRepo.commit(repo, "more")
      sub = Path.join(repo, "sub")

      assert Git.show(sub, sha, "x.txt") == {:ok, "sub\n"}
      assert Git.show(sub, sha, "missing.txt") == :missing
      assert Git.ls_dirs(sub, sha, "apps") == {:ok, ["apps/a"]}
      assert Git.changed_files(sub, from, "HEAD") == {:ok, ["y.txt"]}
      assert {:ok, ["outside.txt", "sub/y.txt"]} = Git.changed_files(repo, from, "HEAD")
    end

    test "show on a directory is an error naming the path", %{repo: repo, base: base} do
      GitRepo.write(repo, "dir/x.txt", "x\n")
      sha = GitRepo.commit(repo, "dir")
      assert {:error, msg} = Git.show(repo, sha, "dir")
      assert msg == "dir at #{sha} is not a file"
      assert {:ok, "x\n"} = Git.show(repo, sha, "dir/x.txt")
      assert :missing = Git.show(repo, base, "dir")
    end

    test "show on a submodule entry is an error", %{repo: repo} do
      sha = GitRepo.git(repo, ["rev-parse", "HEAD"])
      GitRepo.git(repo, ["update-index", "--add", "--cacheinfo", "160000,#{sha},vendor"])
      GitRepo.git(repo, ["commit", "-q", "-m", "gitlink"])
      head = GitRepo.git(repo, ["rev-parse", "HEAD"])
      assert {:error, msg} = Git.show(repo, head, "vendor")
      assert msg =~ "is not a file"
    end

    test "rev_parse resolves a ref and rejects an unknown or option-like one", %{
      repo: repo,
      base: base
    } do
      assert {:ok, ^base} = Git.rev_parse(repo, "main")
      assert {:error, msg} = Git.rev_parse(repo, "nope")
      assert msg =~ "nope"
      assert {:error, _} = Git.rev_parse(repo, "--help")
    end

    test "parents lists one parent for a commit and none for the root", %{repo: repo, base: base} do
      GitRepo.write(repo, "b.txt", "b\n")
      second = GitRepo.commit(repo, "second")
      assert {:ok, [^base]} = Git.parents(repo, second)
      assert {:ok, []} = Git.parents(repo, base)
      assert {:error, _} = Git.parents(repo, "nope")
    end

    test "show returns content, :missing for an absent path, an error for a bad commit", %{
      repo: repo,
      base: base
    } do
      assert {:ok, "one\n"} = Git.show(repo, base, "a.txt")
      assert :missing = Git.show(repo, base, "absent.txt")
      assert :missing = Git.show(repo, base, "no/such/dir/x.txt")
      assert {:error, _} = Git.show(repo, "nope", "a.txt")
    end

    test "changed_files follows a rename to the new path", %{repo: repo, base: base} do
      GitRepo.write(repo, "big.txt", String.duplicate("line of text\n", 20))
      from = GitRepo.commit(repo, "add big")
      GitRepo.git(repo, ["mv", "big.txt", "renamed.txt"])
      GitRepo.write(repo, "new.txt", "new\n")
      GitRepo.commit(repo, "rename and add")

      assert {:ok, files} = Git.changed_files(repo, from, "HEAD")
      assert Enum.sort(files) == ["new.txt", "renamed.txt"]
      assert {:ok, [_ | _]} = Git.changed_files(repo, base, "HEAD")
      assert {:error, _} = Git.changed_files(repo, "nope", "HEAD")
    end

    test "ancestor? answers true, false, or an error", %{repo: repo, base: base} do
      GitRepo.write(repo, "b.txt", "b\n")
      second = GitRepo.commit(repo, "second")
      assert {:ok, true} = Git.ancestor?(repo, base, second)
      assert {:ok, false} = Git.ancestor?(repo, second, base)
      assert {:error, _} = Git.ancestor?(repo, "nope", second)
    end

    test "tree returns the tree sha of a commit", %{repo: repo, base: base} do
      assert {:ok, tree} = Git.tree(repo, base)
      assert tree == GitRepo.git(repo, ["rev-parse", "#{base}^{tree}"])
      assert {:error, _} = Git.tree(repo, "nope")
    end

    test "merge_base returns the fork point or an error", %{repo: repo, base: base} do
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "f.txt", "f\n")
      GitRepo.commit(repo, "f")
      assert {:ok, ^base} = Git.merge_base(repo, "main", "feature")
      assert {:error, _} = Git.merge_base(repo, "main", "nope")
    end
  end
end
