defmodule DebtCeiling.FilesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Files, Rule}

  setup {DebtCeiling.Test.TmpDir, :unique}

  doctest DebtCeiling.Files

  defp touch(dir, rel) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
  end

  defp config(dir, fields), do: struct!(Config, [root: dir] ++ fields)

  defp rule(fields),
    do: Rule.new([name: :r, source: __MODULE__, policy: :ceiling, tier: :hard] ++ fields)

  test "uses the config paths and returns sorted relative paths", %{tmp_dir: dir} do
    for f <- ["lib/b.ex", "lib/a.ex", "lib/sub/c.exs", "lib/readme.md", "test/t.exs"],
        do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([])) ==
             ["lib/a.ex", "lib/b.ex", "lib/sub/c.exs"]
  end

  test "rule paths replace config paths", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "test/t.exs"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule(paths: ["test"])) == ["test/t.exs"]
  end

  test "config and rule excludes are unioned", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/gen/b.ex", "lib/c_gen.ex", "lib/keep.ex"], do: touch(dir, f)

    cfg = config(dir, paths: ["lib"], exclude: ["lib/gen"])

    assert Files.for_rule(cfg, rule(exclude: ["lib/*_gen.ex"])) == ["lib/a.ex", "lib/keep.ex"]
  end

  test "a directory prefix removes everything under it but not look-alike siblings", %{
    tmp_dir: dir
  } do
    for f <- ["lib/gen/a.ex", "lib/gen/deep/b.ex", "lib/generated.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["lib/gen/"]), rule([])) ==
             ["lib/generated.ex"]
  end

  test "a glob exclude matches against the relative path", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/x/b_test.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["**/*_test.ex"]), rule([])) ==
             ["lib/a.ex"]
  end

  test "a configured directory with glob characters in its name is taken literally", %{
    tmp_dir: dir
  } do
    for f <- ["lib/[v1]/a.ex", "lib/v/b.ex", "lib/{a}/c.ex", "lib/a/d.ex", "lib/x*?/e.ex"],
        do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib/[v1]"]), rule([])) == ["lib/[v1]/a.ex"]
    assert Files.for_rule(config(dir, paths: ["lib/{a}"]), rule([])) == ["lib/{a}/c.ex"]
    assert Files.for_rule(config(dir, paths: ["lib/x*?"]), rule([])) == ["lib/x*?/e.ex"]
  end

  test "paths with spaces and glob characters in the root work", %{tmp_dir: dir} do
    root = Path.join(dir, "my [proj] {x}")
    touch(root, "my lib/a b.ex")

    assert Files.for_rule(config(root, paths: ["my lib"]), rule([])) == ["my lib/a b.ex"]
  end

  test "a custom glob selects other files", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/b.md"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([]), "**/*.md") == ["lib/b.md"]
  end

  test "a missing configured path yields []", %{tmp_dir: dir} do
    assert Files.for_rule(config(dir, paths: ["nope"]), rule([])) == []
  end

  test "a single-star glob exclude stays within one directory", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/x/b.ex", "lib/c.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["lib/*.ex"]), rule([])) ==
             ["lib/x/b.ex"]
  end

  test "glob excludes support ?, braces and character classes", %{tmp_dir: dir} do
    for f <- ["lib/a1.ex", "lib/a22.ex", "lib/b.ex", "lib/c.ex", "lib/d.ex"], do: touch(dir, f)

    cfg = config(dir, paths: ["lib"], exclude: ["lib/a?.ex", "lib/{b,c}.ex", "lib/[d].ex"])
    assert Files.for_rule(cfg, rule([])) == ["lib/a22.ex"]
  end

  test "a glob exclude does not walk outside the selected files", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "deps/x/y_test.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["**/*_test.ex"]), rule([])) ==
             ["lib/a.ex"]
  end

  test "paths and excludes are normalized", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/gen/b.ex", "lib/x/c.ex"], do: touch(dir, f)

    cfg = config(dir, paths: ["./lib/"], exclude: ["./lib//gen/", "lib/x/./"])
    assert Files.for_rule(cfg, rule([])) == ["lib/a.ex"]

    assert Files.for_rule(config(dir, paths: ["./lib"]), rule(paths: ["lib//x"])) == [
             "lib/x/c.ex"
           ]
  end

  test "a rule with paths: [] selects nothing", %{tmp_dir: dir} do
    touch(dir, "lib/a.ex")
    assert Files.for_rule(config(dir, paths: ["lib"]), rule(paths: [])) == []
  end

  test "a configured path that is a file is selected when it matches the glob", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/b.md"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib/a.ex", "lib/b.md"]), rule([])) == ["lib/a.ex"]
  end

  test "dotfiles are skipped", %{tmp_dir: dir} do
    for f <- ["lib/.hidden.ex", "lib/a.ex", "lib/.dir/b.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([])) == ["lib/a.ex"]
  end

  # `**/*.ex` has a walk of its own, which has to select what `Path.wildcard/2` does.
  test "Elixir files are found as by a wildcard, through links and odd names too", %{tmp_dir: dir} do
    for file <- ~w(
          lib/a.ex lib/a.exs lib/a.EX lib/ex lib/deep/er/b.ex lib/.hidden.ex lib/.hidden/c.ex lib/deep/.ex
          lib/dir.ex/in.ex lib/v1.2/d.ex lib/é[x]*.ex other/e.ex other/more/f.ex
        ),
        do: touch(dir, file)

    File.mkdir_p!(Path.join(dir, "lib/empty"))
    File.ln_s!("../other", Path.join(dir, "lib/link"))
    File.ln_s!("../other/e.ex", Path.join(dir, "lib/file_link.ex"))
    File.ln_s!("nowhere", Path.join(dir, "lib/dangling.ex"))

    expected =
      Path.join(dir, "lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, dir))
      |> Enum.sort()

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([]), "**/*.ex") == expected
    assert "lib/link/more/f.ex" in expected
  end

  test "a link to a directory that was walked is not followed: no file is listed twice", %{
    tmp_dir: dir
  } do
    for f <- ["lib/a.ex", "lib/sub/b.ex", "other/e.ex"], do: touch(dir, f)
    File.ln_s!("..", Path.join(dir, "lib/up"))
    File.ln_s!(".", Path.join(dir, "lib/sub/self"))
    File.ln_s!("../sub", Path.join(dir, "lib/again"))
    File.ln_s!("../other", Path.join(dir, "lib/o1"))
    File.ln_s!("../other", Path.join(dir, "lib/o2"))

    for glob <- ["**/*.ex", "**/*.{ex,exs}"] do
      assert Files.for_rule(config(dir, paths: ["lib"]), rule([]), glob) ==
               ["lib/a.ex", "lib/o1/e.ex", "lib/sub/b.ex"]
    end
  end

  test "a glob that hits PCRE's limit on a path is an error, not a path it does not match" do
    glob = String.duplicate("**/", 14) <> "b/*.ex"
    matcher = Files.glob_matcher([glob])

    assert matcher.("b/f.ex")

    assert_raise Files.Error, ~r/gave up on .*a\/a\/a.*simplify/, fn ->
      matcher.(String.duplicate("a/", 40) <> "c/f.ex")
    end
  end

  describe "a directory that cannot be read" do
    @describetag :unreadable_dir

    setup %{tmp_dir: dir} do
      for f <- ["lib/a.ex", "lib/sub/b.ex", "lib/sub/deeper/c.md", "lib/other/d.ex"],
          do: touch(dir, f)

      File.chmod!(Path.join(dir, "lib/sub"), 0o000)
      on_exit(fn -> File.chmod(Path.join(dir, "lib/sub"), 0o755) end)
    end

    test "is an error naming it, for each glob, not no files", %{tmp_dir: dir} do
      for glob <- ["**/*.ex", "**/*.{ex,exs}", "**/*.md"] do
        error =
          assert_raise Files.Error, fn ->
            Files.for_rule(config(dir, paths: ["lib"]), rule([]), glob)
          end

        assert error.message =~ "cannot read lib/sub: permission denied"
      end
    end

    test "is not looked at when the glob cannot match in it", %{tmp_dir: dir} do
      assert Files.for_rule(config(dir, paths: ["lib"]), rule([]), "*.ex") == ["lib/a.ex"]
    end

    test "as a configured path too", %{tmp_dir: dir} do
      assert_raise Files.Error, ~r{cannot read lib/sub}, fn ->
        Files.for_rule(config(dir, paths: ["lib/sub"]), rule([]))
      end
    end
  end

  test "\".\" selects from the project root", %{tmp_dir: dir} do
    for f <- ["a.ex", "lib/b.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["."]), rule([])) == ["a.ex", "lib/b.ex"]
  end

  test "\".\" skips the dependencies and the build of the project, not a directory of that name below",
       %{tmp_dir: dir} do
    for f <- ["a.ex", "lib/deps/b.ex", "deps/dep/lib/c.ex", "_build/dev/d.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["."]), rule([])) == ["a.ex", "lib/deps/b.ex"]
    assert Files.for_rule(config(dir, paths: ["deps"]), rule([])) == ["deps/dep/lib/c.ex"]
  end

  test "a file named directly is considered even when hidden or in a dot directory", %{
    tmp_dir: dir
  } do
    for f <- [".dir/b.ex", "lib/.hidden.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: [".dir/b.ex", "lib/.hidden.ex"]), rule([])) ==
             [".dir/b.ex", "lib/.hidden.ex"]
  end

  test "a configured file is matched against the last segment of a glob with a directory part", %{
    tmp_dir: dir
  } do
    for f <- ["lib/a.ex", "lib/b.md"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib/a.ex", "lib/b.md"]), rule([]), "lib/*.ex") ==
             ["lib/a.ex"]
  end

  describe "validate_glob/1" do
    test "accepts well-formed globs" do
      for g <- ["lib/*.ex", "**/*_test.{ex,exs}", "lib/[ab].ex", "lib/a?.ex", "plain/dir"],
          do: assert(Files.validate_glob(g) == :ok)
    end

    test "rejects unclosed braces and classes, naming the glob" do
      for g <- ["lib/{a.ex", "lib/[ab.ex", "lib/[z-a].ex", "lib/[[:foo:]].ex"] do
        assert {:error, msg} = Files.validate_glob(g)
        assert msg =~ g
      end
    end
  end

  test "glob_matcher matches exact paths and globs, normalized" do
    allowed? = Files.glob_matcher(["./lib/a.ex", "lib/gen/**/*.ex"])
    assert allowed?.("lib/a.ex")
    assert allowed?.("lib/gen/x/y.ex")
    refute allowed?.("lib/a.exs")
    refute allowed?.("lib/b.ex")
    refute Files.glob_matcher([]).("lib/a.ex")
  end

  describe "missing_paths/2" do
    test "names configured paths that do not exist, normalized; files and dirs exist", %{
      tmp_dir: dir
    } do
      touch(dir, "lib/a.ex")

      config =
        config(dir, paths: ["lib", "./src/", "lib/a.ex", "lib/b.ex"], default_paths?: false)

      assert Files.missing_paths(config, rule([])) == ["src", "lib/b.ex"]
    end

    test "default paths are not missing one by one; a rule's own paths always count", %{
      tmp_dir: dir
    } do
      config = config(dir, paths: ["lib"], default_paths?: true)

      assert Files.missing_paths(config, rule([])) == []
      assert Files.missing_paths(config, rule(paths: ["lib", "lib"])) == ["lib"]
      assert Files.missing_paths(config, rule(paths: [])) == []
    end
  end

  describe "check_paths/2" do
    test "fails when none of the default paths exists, not when one does", %{tmp_dir: dir} do
      config = config(dir, paths: ["apps/a/lib", "apps/b/lib"], default_paths?: true)

      assert {:error, message} = Files.check_paths(config, rule([]))

      assert message ==
               "none of the default paths exists (apps/a/lib, apps/b/lib): set paths: in .debt_ceiling.exs"

      touch(dir, "apps/b/lib/x.ex")
      assert Files.check_paths(config, rule([])) == :ok
    end

    test "names the apps' lib of an umbrella, not lib", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mix.exs"),
        ~s(defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: "services"]\nend\n)
      )

      File.mkdir_p!(Path.join(dir, "services/web"))
      config = config(dir, paths: ["lib"], default_paths?: true)

      assert Files.check_paths(config, rule([])) ==
               {:error,
                "none of the default paths exists (services/*/lib): set paths: in .debt_ceiling.exs"}
    end

    test "names configured paths that do not exist", %{tmp_dir: dir} do
      config = config(dir, paths: ["lib"], default_paths?: false)
      assert Files.check_paths(config, rule([])) == {:error, "configured path lib does not exist"}

      assert Files.check_paths(config, rule(paths: ["a", "b"])) ==
               {:error, "configured paths a, b do not exist"}

      assert Files.check_paths(config, rule(paths: [])) == :ok
    end
  end

  describe "listed/4" do
    alias DebtCeiling.Runner.Once

    test "is what list/3 gives, listed once for the rules of a run", %{tmp_dir: dir} do
      for f <- ["lib/a.ex", "lib/sub/b.exs", "lib/c.sql", "lib/.hidden/d.ex"], do: touch(dir, f)
      cfg = config(dir, paths: ["lib"])
      r = rule([])

      Once.scope(fn once ->
        for glob <- ["**/*.{ex,exs}", "**/*.ex", "**/*", "**/*.sql", "sub/*.exs"] do
          listed = Files.listed(cfg, r, glob, once)
          assert listed == %{"lib" => Files.list(dir, "lib", glob)}, glob
        end

        # What the first listing saw is what the run uses.
        touch(dir, "lib/late.ex")

        assert Files.for_rule(cfg, r, "**/*.ex", Files.listed(cfg, r, "**/*.ex", once)) ==
                 ["lib/a.ex"]

        assert Files.list(dir, "lib", "**/*.ex") |> Enum.sort() == ["lib/a.ex", "lib/late.ex"]
      end)
    end

    test "a file named as a path and a glob that is not deep are listed as they are", %{
      tmp_dir: dir
    } do
      for f <- ["lib/a.ex", "lib/sub/b.ex", "mix.exs"], do: touch(dir, f)
      cfg = config(dir, paths: ["mix.exs", "lib"])

      Once.scope(fn once ->
        assert Files.listed(cfg, rule([]), "*.ex", once) ==
                 %{"mix.exs" => [], "lib" => ["lib/a.ex"]}

        assert Files.listed(cfg, rule([]), "**/*.exs", once)["mix.exs"] == ["mix.exs"]
      end)
    end

    test "is not shared between roots", %{tmp_dir: dir} do
      touch(dir, "one/lib/a.ex")
      touch(dir, "two/lib/b.ex")

      Once.scope(fn once ->
        a = Files.listed(config(Path.join(dir, "one"), paths: ["lib"]), rule([]), "**/*.ex", once)
        b = Files.listed(config(Path.join(dir, "two"), paths: ["lib"]), rule([]), "**/*.ex", once)
        assert a == %{"lib" => ["lib/a.ex"]}
        assert b == %{"lib" => ["lib/b.ex"]}
      end)
    end
  end
end
