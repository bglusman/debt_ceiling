defmodule DebtCeiling.ContextTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp context(dir) do
    %Context{
      root: dir,
      config: %Config{root: dir},
      rule: Rule.new(name: :r, source: __MODULE__, policy: :ceiling, tier: :hard),
      cache_dir: Path.join(dir, "_build/debt_ceiling"),
      today: ~D[2026-12-23]
    }
  end

  describe "read_file/2" do
    test "gives the text of a file under the root", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), "x = 1\n")
      assert Context.read_file(context(dir), "lib/a.ex") == {:ok, "x = 1\n"}
    end

    test "a file that is not valid UTF-8 is an error naming it", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bin.ex"), <<"x = \"", 255, "\"">>)
      assert Context.read_file(context(dir), "bin.ex") == {:error, "bin.ex: not valid UTF-8"}
    end

    test "a file that cannot be read is an error naming it and why", %{tmp_dir: dir} do
      assert Context.read_file(context(dir), "lib/gone.ex") ==
               {:error, "lib/gone.ex: cannot be read: no such file or directory"}
    end
  end

  describe "parse_file/2" do
    test "gives the AST and the comments", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.ex"), "f(1) # note\n")

      assert {:ok, {:f, [line: 1], [1]}, [%{line: 1, text: "# note"}]} =
               Context.parse_file(context(dir), "a.ex")
    end

    test "takes the options of the parser", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.ex"), "f(1)\n")

      assert {:ok, {:f, meta, [1]}, []} =
               Context.parse_file(context(dir), "a.ex", columns: true)

      assert meta[:column] == 1
    end

    test "a file that does not parse is an error with its file and line", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "bad.ex"),
        "defmodule Bad do\n  def f do\n    x = (1 +\n  end\nend\n"
      )

      assert Context.parse_file(context(dir), "bad.ex") ==
               {:error, "bad.ex:4: unexpected reserved word: end"}
    end

    test "a missing terminator reports the line where the file ends", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "open.ex"), "defmodule Open do\n")

      assert Context.parse_file(context(dir), "open.ex") ==
               {:error, "open.ex:2: missing terminator: end"}
    end

    test "a file that cannot be read or is not UTF-8 is the error of read_file/2", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bin.ex"), <<"x = \"", 255, "\"">>)
      assert Context.parse_file(context(dir), "bin.ex") == {:error, "bin.ex: not valid UTF-8"}

      assert Context.parse_file(context(dir), "gone.ex") ==
               {:error, "gone.ex: cannot be read: no such file or directory"}
    end
  end
end
