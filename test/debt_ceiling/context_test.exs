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

  describe "in a run" do
    alias DebtCeiling.Runner.Once

    test "a file read or parsed is the same for the rules of the run", %{tmp_dir: dir} do
      path = Path.join(dir, "a.ex")
      File.write!(path, "f(1)\n")

      Once.scope(fn once ->
        ctx = %{context(dir) | once: once}
        # A rule that has not started yet will ask for the file, so it is kept.
        Once.plan(once, dir, :later, ["a.ex"])
        assert {:ok, "f(1)\n"} = Context.read_file(ctx, "a.ex")
        assert {:ok, {:f, _, [1]}, []} = Context.parse_file(ctx, "a.ex")

        File.write!(path, "g(2)\n")
        assert {:ok, "f(1)\n"} = Context.read_file(ctx, "a.ex")
        assert {:ok, {:f, _, [1]}, []} = Context.parse_file(ctx, "a.ex")

        # Other options are another parse of the text read; another root is another file.
        assert {:ok, {:f, [line: 1, column: 1], [1]}, []} =
                 Context.parse_file(ctx, "a.ex", columns: true)

        other = Path.join(dir, "other")
        File.mkdir_p!(other)
        File.write!(Path.join(other, "a.ex"), "h(3)\n")
        Once.plan(once, other, :later, ["a.ex"])
        assert {:ok, {:h, _, [3]}, []} = Context.parse_file(%{ctx | root: other}, "a.ex")
      end)

      # Without a run nothing is kept.
      ctx = context(dir)
      assert {:ok, "g(2)\n"} = Context.read_file(ctx, "a.ex")
    end

    test "an error is the same each time", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bad.ex"), "defmodule (")

      Once.scope(fn once ->
        ctx = %{context(dir) | once: once}
        Once.plan(once, dir, :later, ["bad.ex"])
        first = Context.parse_file(ctx, "bad.ex")
        assert {:error, "bad.ex:" <> _} = first
        assert Context.parse_file(ctx, "bad.ex") == first
      end)
    end

    def encode(literal, meta), do: {:ok, {:__block__, meta, [literal]}}

    test "a function option that captures nothing is the same parse; one that captures is not",
         %{tmp_dir: dir} do
      path = Path.join(dir, "a.ex")
      File.write!(path, "f(1)\n")

      Once.scope(fn once ->
        ctx = %{context(dir) | once: once}
        Once.plan(once, dir, :later, ["a.ex"])
        local = fn literal, meta -> {:ok, {:__block__, meta, [literal]}} end
        {:ok, first, []} = Context.parse_file(ctx, "a.ex", literal_encoder: local)
        assert {:f, _, [{:__block__, _, [1]}]} = first

        # The text is the run's, so rewrite what the parse is kept from.
        File.write!(path, "g(2)\n")
        {:ok, again, []} = Context.parse_file(ctx, "a.ex", literal_encoder: local)
        assert again == first

        external = &__MODULE__.encode/2
        {:ok, one, []} = Context.parse_file(ctx, "a.ex", literal_encoder: external)
        {:ok, two, []} = Context.parse_file(ctx, "a.ex", literal_encoder: external)
        assert one == two

        size = :ets.info(once, :size)
        token = System.unique_integer()
        capturing = fn literal, meta -> {:ok, {:__block__, [token: token] ++ meta, [literal]}} end
        {:ok, kept, []} = Context.parse_file(ctx, "a.ex", literal_encoder: capturing)
        assert {:f, _, [{:__block__, [{:token, ^token} | _], [1]}]} = kept
        assert :ets.info(once, :size) == size
      end)
    end
  end
end
