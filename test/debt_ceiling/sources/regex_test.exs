defmodule DebtCeiling.Sources.RegexTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Files, Rule}
  alias DebtCeiling.Sources.Regex, as: Source

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp write(dir, files) do
    for {path, content} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end
  end

  # Runs the source on the files the runner would give it: the rule's, selected with `file_glob/1`.
  defp run(dir, opts, config \\ []) do
    config = struct!(Config, [root: dir, paths: ["lib"]] ++ config)
    rule = rule(opts)
    run_on(dir, opts, Files.for_rule(config, rule, Source.file_glob(opts)), config)
  end

  defp run_on(dir, opts, files, config \\ nil) do
    ctx = %Context{
      root: dir,
      config: config || struct!(Config, root: dir, paths: ["lib"]),
      rule: rule(opts),
      cache_dir: Path.join(dir, "_build/debt_ceiling"),
      today: ~D[2026-12-21],
      files: files
    }

    Source.findings(ctx, opts)
  end

  defp rule(opts),
    do: Rule.new(name: :todo, source: Source, policy: :ceiling, tier: :hard, opts: opts)

  defp found(dir, opts, config \\ []) do
    assert {:ok, findings} = run(dir, opts, config)
    Enum.map(findings, &{&1.file, &1.line})
  end

  test "id, default policy and option keys" do
    assert Source.id() == :regex
    assert Source.default_policy() == :ceiling
    assert Source.option_keys() == [:regex, :glob, :allowed_in, :exempt_marker]
  end

  test "explain/1 names the regex, the files read, where it is allowed and the marker" do
    {:ok, opts} =
      Source.validate_opts(
        regex: "warehouse\\.",
        glob: "**/*.sql",
        allowed_in: ["priv/legacy/**"],
        exempt_marker: "-- seam:"
      )

    assert Source.explain(opts) ==
             """
             Counts each match of ~r/warehouse\\./u in files matching **/*.sql under the rule's \
             paths (one finding per match, at the line where it starts).
             Not counted in: priv/legacy/**
             Exempt: a match on a line that contains "-- seam:", or on the line after a line \
             that contains it and no match.\
             """

    assert Source.explain(regex: ~r/TODO/) =~
             "Counts each match of ~r/TODO/ in files matching **/* "

    assert Source.explain(regex: ~r/TODO/) =~ "Not counted in: (no files)\n"
    assert Source.explain(regex: ~r/TODO/) =~ "Exempt: nothing (no exempt_marker)"
    assert Source.explain(regex: ~r{a/b}i) =~ "Counts each match of ~r/a\\/b/i in"
  end

  test "the default message shows a string regex as a sigil", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}])
    assert {:ok, [finding]} = run(dir, regex: "TO+DO")
    assert finding.message == "match of regex ~r/TO+DO/u"
  end

  test "one finding per match with its line, in every file under the paths", %{tmp_dir: dir} do
    write(dir, [
      {"lib/a.ex", "ok\nTODO one TODO two\nok\nTODO three\n"},
      {"lib/b.txt", "TODO\n"},
      {"lib/sub/c.md", "x\n\nTODO\n"},
      {"other/d.ex", "TODO\n"}
    ])

    assert found(dir, regex: ~r/TODO/) ==
             [
               {"lib/a.ex", 2},
               {"lib/a.ex", 2},
               {"lib/a.ex", 4},
               {"lib/b.txt", 1},
               {"lib/sub/c.md", 3}
             ]
  end

  test "a finding carries kind, key, no scope and the default message", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}])
    assert {:ok, [f]} = run(dir, regex: ~r/TODO/)
    assert {f.rule, f.kind, f.key, f.scope} == {:todo, :regex, ["lib/a.ex"], nil}
    assert f.message == "match of regex ~r/TODO/"
  end

  test "a custom message replaces the default", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}])
    assert {:ok, [f]} = run(dir, regex: ~r/TODO/, message: "no todos")
    assert f.message == "no todos"
  end

  test "two matches on one line are two findings", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO TODO\n"}])
    assert {:ok, [_, _]} = run(dir, regex: ~r/TODO/)
  end

  test "the line is that of the match start for a multi-line match", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "a\nfoo(\n  bar)\nz\n"}])
    assert found(dir, regex: ~r/foo\(\s+bar\)/) == [{"lib/a.ex", 2}]
  end

  test "file_glob/1 is the glob: option, every file by default" do
    assert Source.file_glob(regex: "a", glob: "**/*.sql") == "**/*.sql"
    assert Source.file_glob(regex: "a") == "**/*"
  end

  test "reads the context's files, not its own selection", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}, {"lib/b.ex", "TODO\n"}, {"priv/c.sql", "TODO\n"}])
    files = ["lib/b.ex", "priv/c.sql"]
    assert {:ok, findings} = run_on(dir, [regex: ~r/TODO/], files)
    assert Enum.map(findings, & &1.file) == files
  end

  test "glob narrows the files and defaults to everything", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}, {"lib/b.md", "TODO\n"}, {"lib/s/c.md", "TODO\n"}])
    assert found(dir, regex: ~r/TODO/, glob: "**/*.md") == [{"lib/b.md", 1}, {"lib/s/c.md", 1}]
    assert found(dir, regex: ~r/TODO/, glob: "*.ex") == [{"lib/a.ex", 1}]
  end

  test "config exclude is respected", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}, {"lib/gen/b.ex", "TODO\n"}])
    assert found(dir, [regex: ~r/TODO/], exclude: ["lib/gen"]) == [{"lib/a.ex", 1}]
  end

  test "allowed_in exempts exact paths and globs", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}, {"lib/ok/b.ex", "TODO\n"}, {"lib/c.ex", "TODO\n"}])

    assert found(dir, regex: ~r/TODO/, allowed_in: ["lib/a.ex", "lib/ok/**"]) == [{"lib/c.ex", 1}]
  end

  test "binary files (a NUL in the first 8 KB) are skipped, a later NUL is not", %{tmp_dir: dir} do
    write(dir, [
      {"lib/bin.dat", "TODO\0TODO"},
      {"lib/late.txt", String.duplicate("a", 8192) <> "\0TODO\n"}
    ])

    assert found(dir, regex: ~r/TODO/) == [{"lib/late.txt", 1}]
  end

  test "invalid UTF-8 fails a unicode regex's rule and is read as bytes otherwise", %{
    tmp_dir: dir
  } do
    write(dir, [{"lib/latin.txt", "caf\xE9 TODO\n"}, {"lib/ok.txt", "TODO\n"}])
    assert run(dir, regex: ~r/TODO/u) == {:error, "lib/latin.txt: not valid UTF-8"}
    assert run(dir, regex: "TODO") == {:error, "lib/latin.txt: not valid UTF-8"}
    assert found(dir, regex: ~r/TODO/) == [{"lib/latin.txt", 1}, {"lib/ok.txt", 1}]
  end

  test "a binary file is skipped even when it is not valid UTF-8", %{tmp_dir: dir} do
    write(dir, [{"lib/bin.dat", "\xFF\0TODO"}, {"lib/ok.txt", "TODO\n"}])
    assert found(dir, regex: "TODO") == [{"lib/ok.txt", 1}]
  end

  test "a string regex is compiled as unicode", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "café\n"}])
    assert found(dir, regex: "^caf.$") == [{"lib/a.ex", 1}]
  end

  describe "exempt_marker" do
    test "on the match's line, or alone on the line above, exempts it", %{tmp_dir: dir} do
      write(dir, [
        {"lib/a.ex",
         "TODO a # ok:todo\n# ok:todo\nTODO b\nTODO c\n\nTODO d\n# unrelated ok:todo\n\nTODO e\n"}
      ])

      assert found(dir, regex: ~r/TODO/, exempt_marker: "ok:todo") ==
               [{"lib/a.ex", 4}, {"lib/a.ex", 6}, {"lib/a.ex", 9}]
    end

    test "a marker on a line with a match exempts that line only", %{tmp_dir: dir} do
      write(dir, [{"lib/a.ex", "# TODO 1 ok:todo\n# TODO 2\n"}])
      assert found(dir, regex: ~r/TODO/, exempt_marker: "ok:todo") == [{"lib/a.ex", 2}]
    end

    test "a marker on a line with no match exempts the next line only", %{tmp_dir: dir} do
      write(dir, [{"lib/a.ex", "# ok:todo\nTODO 1\nTODO 2\n"}])
      assert found(dir, regex: ~r/TODO/, exempt_marker: "ok:todo") == [{"lib/a.ex", 3}]
    end

    test "a marker on a later line does not exempt", %{tmp_dir: dir} do
      write(dir, [{"lib/a.ex", "TODO\nok:todo\n"}])
      assert found(dir, regex: ~r/TODO/, exempt_marker: "ok:todo") == [{"lib/a.ex", 1}]
    end
  end

  describe "validate_opts/1" do
    test "stores a compiled regex, keeping a given Regex's own flags" do
      assert {:ok, opts} = Source.validate_opts(regex: "a.c")
      assert %Regex{} = opts[:regex]
      assert :unicode in Regex.opts(opts[:regex])
      assert {:ok, opts} = Source.validate_opts(regex: ~r/a/i)
      assert {Regex.source(opts[:regex]), Regex.opts(opts[:regex])} == {"a", [:caseless]}
      assert {:ok, [regex: again]} = Source.validate_opts(opts)
      assert Regex.source(again) == "a"
    end

    test "regex is required" do
      assert {:error, msg} = Source.validate_opts([])
      assert msg =~ "regex is required"
    end

    # PCRE's wording differs between OTP versions ("missing )" on OTP 27, "missing closing
    # parenthesis" on PCRE2), so only the string and the position are pinned.
    test "an invalid regex string names the string and the problem" do
      assert {:error, msg} = Source.validate_opts(regex: "foo(")
      assert msg =~ ~s(regex "foo(" does not compile: ) and msg =~ "position"
    end

    test "a non-regex, non-string value is an error" do
      for bad <- [nil, 1, :todo, "", {:a, :b}] do
        assert {:error, msg} = Source.validate_opts(regex: bad)
        assert msg =~ "regex"
      end
    end

    test "an empty Regex is an error, like an empty string" do
      for empty <- [~r//, ~r//u, Regex.compile!("")] do
        assert Source.validate_opts(regex: empty) ==
                 {:error, "regex must not be empty: it matches at every offset"}
      end
    end

    test "bad glob, allowed_in, exempt_marker and message are errors" do
      base = [regex: "a"]
      assert {:error, msg} = Source.validate_opts(base ++ [glob: "{a"])
      assert msg =~ "glob" and msg =~ "{a"
      assert {:error, msg} = Source.validate_opts(base ++ [glob: ""])
      assert msg =~ "glob"
      assert {:error, msg} = Source.validate_opts(base ++ [glob: 3])
      assert msg =~ "glob"
      assert {:error, msg} = Source.validate_opts(base ++ [allowed_in: "lib"])
      assert msg =~ "allowed_in"
      assert {:error, msg} = Source.validate_opts(base ++ [allowed_in: ["[a"]])
      assert msg =~ "allowed_in"
      assert {:error, msg} = Source.validate_opts(base ++ [exempt_marker: ""])
      assert msg =~ "exempt_marker"
      assert {:error, msg} = Source.validate_opts(base ++ [message: 1])
      assert msg =~ "message"
    end

    test "findings/2 returns the validation error rather than raising", %{tmp_dir: dir} do
      assert {:error, msg} = run(dir, regex: "foo(")
      assert msg =~ "foo("
    end
  end

  test "a zero-length match is one finding per match, on the right line", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "a\n\nb\n"}])

    assert found(dir, regex: ~r/^/m) == [{"lib/a.ex", 1}, {"lib/a.ex", 2}, {"lib/a.ex", 3}]
  end

  test "CRLF files count lines by LF", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "a\r\nTODO\r\nb\r\nTODO\r\n"}])
    assert found(dir, regex: ~r/TODO/) == [{"lib/a.ex", 2}, {"lib/a.ex", 4}]
    assert found(dir, regex: ~r/TODO\r$/m) == [{"lib/a.ex", 2}, {"lib/a.ex", 4}]
  end

  test "a regex that hits PCRE's match limit on a file is an error naming it, not zero", %{
    tmp_dir: dir
  } do
    # Lazy quantifiers over a long file: PCRE gives up without saying so, unless asked.
    regex = ~r/select[\s\S]*?from[\s\S]*?legacy_table/
    long = String.duplicate("select a from b\n", 4_000)
    write(dir, [{"lib/a.ex", "x\n"}, {"lib/b.ex", long <> "legacy tab\n"}])

    assert {:error, msg} = run(dir, regex: regex)
    assert msg =~ "lib/b.ex" and msg =~ "match limit"

    # The same regex on a short file counts.
    write(dir, [{"lib/b.ex", "select a from b from legacy_table\n"}])
    assert found(dir, regex: regex) == [{"lib/b.ex", 1}]
  end

  test "a source file that cannot be read is an error naming it", %{tmp_dir: dir} do
    write(dir, [{"lib/a.ex", "TODO\n"}])
    path = Path.join(dir, "lib/a.ex")
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o644) end)

    case File.read(path) do
      {:error, :eacces} ->
        assert {:error, msg} = run(dir, regex: ~r/TODO/)
        assert msg =~ "lib/a.ex" and msg =~ "cannot be read"

      {:ok, _} ->
        # Running as root: chmod does not stop the read, so the file is searched.
        assert found(dir, regex: ~r/TODO/) == [{"lib/a.ex", 1}]
    end
  end
end
