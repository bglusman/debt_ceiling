defmodule DebtCeiling.Compiler.PrivateTagsTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Compiler.PrivateTags

  test "finds @doc debt: above a private function, macro or guard" do
    source = """
    defmodule A do
      @doc debt: [reason: "a"]
      defp one(x, y), do: {x, y}

      @doc debt: [reason: "b"]
      @spec two() :: :ok
      defp two do
        :ok
      end

      @doc debt: [reason: "c"]
      defmacrop three(x) when is_atom(x), do: x

      @doc debt: [reason: "d"]
      defguardp four(x) when is_atom(x)
    end
    """

    assert PrivateTags.scan(source) == [
             {2, "one/2"},
             {5, "two/0"},
             {11, "three/1"},
             {14, "four/1"}
           ]
  end

  test "a tag above a public definition is not one, whatever private ones follow" do
    source = """
    defmodule A do
      @doc "text"
      @doc debt: [reason: "a"], since: "1.0"
      def one, do: two()
      defp two, do: :ok

      @doc debt: [reason: "b"]
      defmacro three, do: :ok
      defp four, do: :ok

      @doc debt: [reason: "c"]
      @callback five() :: :ok
      defp six, do: :ok

      @doc debt: [reason: "d"]
      defdelegate seven(x), to: B
      defp eight, do: :ok

      @doc debt: [reason: "e"]
      defguard nine(x) when is_atom(x)
      defp ten, do: :ok

      @doc false
      defp eleven, do: :ok
    end
    """

    assert PrivateTags.scan(source) == []
  end

  test "a macro that defines a function takes the tag, as far as can be told from its name" do
    source = """
    defmodule A do
      @doc debt: [reason: "a"]
      defmemo one(x), do: x
      defp two, do: :ok

      @doc debt: [reason: "b"]
      Memo.defcached three(x), do: x
      defp four, do: :ok

      @doc debt: [reason: "c"]
      defstruct [:x]
      defp five, do: :ok

      @doc debt: [reason: "d"]
      attr :x, :string
      defoverridable one: 1
      defp six, do: :ok
    end
    """

    assert PrivateTags.scan(source) == [{14, "six/0"}]
  end

  test "looks into nested modules, conditionals and quotes, each on its own" do
    source = """
    defmodule A do
      @doc debt: [reason: "outer"]
      defmodule B do
        defp not_this, do: :ok
        @doc debt: [reason: "inner"]
        defp this, do: :ok
      end
      def outer, do: :ok

      if true do
        @doc debt: [reason: "conditional"]
        defp that, do: :ok
      end

      for name <- [:x] do
        @doc debt: [reason: "generated"]
        defp unquote(name)(a), do: a
      end
    end
    """

    assert PrivateTags.scan(source) == [{5, "this/0"}, {11, "that/0"}, {16, "unquote(name)/1"}]
  end

  test "source without tags, without code, or that does not parse has none" do
    for source <- [
          "",
          "# debt:",
          "defmodule A do\n",
          "@doc debt: [reason: \"a\"]",
          <<255, "debt">>
        ] do
      assert PrivateTags.scan(source) == []
    end
  end
end
