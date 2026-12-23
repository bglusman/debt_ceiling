defmodule DebtCeiling.BaselineTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias DebtCeiling.Baseline
  alias DebtCeiling.Finding

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp baseline(rows, rule \\ :r), do: %Baseline{rule: rule, rows: rows}

  defp key_column do
    StreamData.string(:printable, min_length: 1, max_length: 8)
    |> StreamData.map(&String.replace(&1, ["\t", "\n", "\r"], "x"))
    |> StreamData.map(&String.replace(&1, ~r/^[#<=>]+/, "x"))
  end

  property "format then parse round-trips" do
    check all(
            rows <-
              StreamData.map_of(
                StreamData.list_of(key_column(), min_length: 1, max_length: 4),
                StreamData.integer(0..1000),
                max_length: 8
              )
          ) do
      b = baseline(rows)
      assert Baseline.validate(b) == :ok
      assert Baseline.parse(Baseline.format(b), :r) == {:ok, b}
    end
  end

  test "total is the sum of the rows" do
    assert Baseline.total(baseline(%{["a"] => 2, ["b", "c"] => 5})) == 7
    assert Baseline.total(baseline(%{})) == 0
  end

  test "path/2" do
    assert Baseline.path("/p", :debt_calls) == "/p/.debt_ceiling/debt_calls.txt"
  end

  test "zero debt formats to the header only and parses back empty" do
    text = Baseline.format(baseline(%{}))
    assert text == "# rule: r\n# version: 1\n"
    assert Baseline.parse(text, :r) == {:ok, baseline(%{})}
  end

  test "a row with the count 0 is written and read back" do
    text = Baseline.format(baseline(%{["a"] => 0, ["b"] => 1}))
    assert text == "# rule: r\n# version: 1\na\t0\nb\t1\n"
    assert Baseline.parse(text, :r) == {:ok, baseline(%{["a"] => 0, ["b"] => 1})}
    assert Baseline.total(baseline(%{["a"] => 0})) == 0
  end

  test "format sorts rows and ignores insertion order" do
    pairs = [{["b", "x"], 1}, {["a"], 2}, {["a", "b"], 3}, {["c"], 4}]
    expected = "# rule: r\n# version: 1\na\t2\na\tb\t3\nb\tx\t1\nc\t4\n"
    assert Baseline.format(baseline(Map.new(pairs))) == expected
    assert Baseline.format(baseline(Map.new(Enum.reverse(pairs)))) == expected
  end

  test "parse accepts a missing trailing newline, blank lines, CRLF and other comments" do
    text = "# rule: r\r\n# version: 1\n# note\n\na\t2\r\nb\t3"
    assert Baseline.parse(text, :r) == {:ok, baseline(%{["a"] => 2, ["b"] => 3})}
  end

  test "parse accepts a file without a rule header" do
    assert Baseline.parse("a\t1\n", :r) == {:ok, baseline(%{["a"] => 1})}
  end

  test "conflict markers give :conflict" do
    for marker <- ["<<<<<<< HEAD", "=======", ">>>>>>> branch"] do
      text = "# rule: r\n# version: 1\na\t1\n#{marker}\nb\t2\n"
      assert Baseline.parse(text, :r) == {:error, :conflict}
    end
  end

  test "a malformed count names the line number" do
    for bad <- ["a\tx", "a\t00", "a\t-1", "a\t1.5", "a\t", "a", "a\t 2"] do
      assert {:error, msg} = Baseline.parse("# rule: r\n# version: 1\n#{bad}\n", :r)
      assert msg =~ "line 3", "expected line number for #{inspect(bad)}: #{msg}"
    end
  end

  test "an empty key column is allowed but a lone count is not" do
    assert {:ok, %{rows: %{["a", ""] => 1}}} = Baseline.parse("a\t\t1\n", :r)
  end

  test "a duplicate key is an error naming the line" do
    assert {:error, msg} = Baseline.parse("a\t1\na\t2\n", :r)
    assert msg =~ "line 2"
    assert msg =~ "duplicate"
  end

  test "a header naming another rule is an error" do
    assert {:error, msg} = Baseline.parse("# rule: other\n# version: 1\n", :r)
    assert msg =~ "other"
    assert msg =~ "line 1"
  end

  test "an unsupported version is an error" do
    assert {:error, msg} = Baseline.parse("# rule: r\n# version: 2\n", :r)
    assert msg =~ "version"
  end

  test "from_findings counts by key" do
    f = fn key -> Finding.new(rule: :r, kind: :k, file: "a", message: "m", key: key) end

    findings = [
      f.(["a"]),
      f.(["a"]),
      f.(["b", "c"]),
      Finding.new(rule: :r, kind: :k, file: "z", message: "m")
    ]

    assert Baseline.from_findings(:r, findings) ==
             baseline(%{["a"] => 2, ["b", "c"] => 1, ["z"] => 1})

    assert Baseline.from_findings(:r, []) == baseline(%{})
  end

  test "from_findings sums the findings' counts, and a count of 0 keeps its row" do
    f = fn key, count ->
      Finding.new(rule: :r, kind: :k, file: "a", message: "m", key: key, count: count)
    end

    findings = [f.(["a"], 30), f.(["a"], 12), f.(["tag"], 0), f.(["b"], 0), f.(["b"], 2)]

    assert Baseline.from_findings(:r, findings) ==
             baseline(%{["a"] => 42, ["tag"] => 0, ["b"] => 2})
  end

  test "validate rejects keys that cannot be formatted" do
    for key <- [
          ["a\tb"],
          ["a\nb"],
          ["a\rb"],
          ["#a"],
          ["<<<<<<< x"],
          ["=======", "y"],
          [">>>>>>>"]
        ] do
      assert {:error, msg} = Baseline.validate(baseline(%{key => 1}))
      assert msg =~ "key"
    end

    assert Baseline.validate(baseline(%{["a", "#b"] => 1})) == :ok
    assert {:error, _} = Baseline.validate(baseline(%{["a\tb"] => 0}))
  end

  test "validate rejects a key that is not a non-empty list of strings, without raising" do
    for key <- [[:atom], "lib/a.ex", [1], ["a", :b], nil, ["a" | "b"]] do
      assert Baseline.validate(baseline(%{key => 1})) ==
               {:error,
                "baseline for rule r: key #{inspect(key)} is not a non-empty list of strings"}
    end
  end

  test "write creates the directory and read returns what was written", %{tmp_dir: root} do
    b = baseline(%{["lib/a.ex"] => 3})
    assert Baseline.read(root, :r) == :missing
    assert Baseline.write(root, b) == :ok
    assert File.read!(Baseline.path(root, :r)) == Baseline.format(b)
    assert Baseline.read(root, :r) == {:ok, b}
  end

  test "write refuses an unformattable key and writes nothing", %{tmp_dir: root} do
    assert {:error, msg} = Baseline.write(root, baseline(%{["a\tb"] => 1}))
    assert msg =~ "key"
    assert Baseline.read(root, :r) == :missing
  end

  test "write reports a filesystem failure instead of raising", %{tmp_dir: root} do
    File.write!(Path.join(root, ".debt_ceiling"), "a file, not a directory")
    assert {:error, msg} = Baseline.write(root, baseline(%{}))
    assert msg =~ ".debt_ceiling"
  end

  test "read surfaces conflicts, parse errors and unreadable paths", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, ".debt_ceiling"))
    File.write!(Baseline.path(root, :r), "<<<<<<< HEAD\n")
    assert Baseline.read(root, :r) == {:error, :conflict}

    File.write!(Baseline.path(root, :r), "a\tx\n")
    assert {:error, msg} = Baseline.read(root, :r)
    assert msg =~ "r.txt"
    assert msg =~ "line 1"

    File.rm!(Baseline.path(root, :r))
    File.mkdir_p!(Baseline.path(root, :r))
    assert {:error, msg} = Baseline.read(root, :r)
    assert msg =~ "r.txt"
  end

  test "validate rejects counts that are not non-negative integers" do
    for count <- [-1, 1.5, "3", nil, :a] do
      assert {:error, msg} = Baseline.validate(baseline(%{["a"] => count}))
      assert msg =~ "count"
    end

    assert Baseline.validate(baseline(%{["a"] => 0})) == :ok
  end

  test "write refuses a bad count and writes nothing", %{tmp_dir: root} do
    assert {:error, msg} = Baseline.write(root, baseline(%{["a"] => -1}))
    assert msg =~ "count"
    assert Baseline.read(root, :r) == :missing
  end

  test "a write deletes this rule's temp files older than 60 seconds", %{tmp_dir: root} do
    dir = Path.join(root, ".debt_ceiling")
    File.mkdir_p!(dir)
    old = System.os_time(:second) - 61

    files = %{
      ".r.txt.123.tmp" => old,
      ".r.txt.456.tmp" => System.os_time(:second),
      ".r.txt.999.123.tmp" => old,
      ".r.txt.999.456.tmp" => System.os_time(:second),
      ".r.txt.txt.1.tmp" => old,
      ".other.txt.7.tmp" => old,
      ".r.txt.x.tmp" => old
    }

    for {name, mtime} <- files do
      File.write!(Path.join(dir, name), "x")
      File.touch!(Path.join(dir, name), mtime)
    end

    assert Baseline.write(root, baseline(%{["a"] => 1})) == :ok

    assert dir |> File.ls!() |> Enum.sort() ==
             [
               ".other.txt.7.tmp",
               ".r.txt.456.tmp",
               ".r.txt.999.456.tmp",
               ".r.txt.txt.1.tmp",
               ".r.txt.x.tmp",
               "r.txt"
             ]
  end

  test "a successful write leaves no temp file behind", %{tmp_dir: root} do
    assert Baseline.write(root, baseline(%{["a"] => 1})) == :ok
    assert Baseline.write(root, baseline(%{["a"] => 2})) == :ok
    assert File.ls!(Path.join(root, ".debt_ceiling")) == ["r.txt"]
  end

  test "a failed write removes its temp file and returns an error", %{tmp_dir: root} do
    File.mkdir_p!(Baseline.path(root, :r))
    assert {:error, msg} = Baseline.write(root, baseline(%{["a"] => 1}))
    assert msg =~ "r.txt"
    assert File.ls!(Path.join(root, ".debt_ceiling")) == ["r.txt"]
  end

  test "read prefixes a wrong-rule header error with the file path relative to the root", %{
    tmp_dir: root
  } do
    File.mkdir_p!(Path.join(root, ".debt_ceiling"))
    File.write!(Baseline.path(root, :r), "# rule: other\n# version: 1\n")
    assert {:error, msg} = Baseline.read(root, :r)
    assert msg =~ ".debt_ceiling/r.txt: line 1"
    assert msg =~ "other"
    refute msg =~ root
  end

  test "read and write errors name paths relative to the root", %{tmp_dir: root} do
    File.mkdir_p!(Baseline.path(root, :r))
    assert {:error, "cannot read .debt_ceiling/r.txt: " <> _} = Baseline.read(root, :r)

    assert {:error, "cannot write .debt_ceiling/r.txt: " <> _} =
             Baseline.write(root, baseline(%{}))

    File.rm_rf!(Path.join(root, ".debt_ceiling"))
    File.write!(Path.join(root, ".debt_ceiling"), "a file")
    assert {:error, "cannot create .debt_ceiling: " <> _} = Baseline.write(root, baseline(%{}))
  end

  test "relative_path/1 is the baseline's path relative to the root" do
    assert Baseline.relative_path(:config_reads) == ".debt_ceiling/config_reads.txt"
    assert Baseline.path("/p", :config_reads) == "/p/.debt_ceiling/config_reads.txt"
  end
end
