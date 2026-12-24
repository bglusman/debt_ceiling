defmodule DebtCeiling.Sources.PatternMatchTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}
  alias DebtCeiling.Sources.Pattern

  setup {DebtCeiling.Test.TmpDir, :unique}

  # The lines of the findings that `pattern` makes in `source`, written as lib/a.ex.
  defp lines(dir, source, pattern, opts \\ []) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), source)
    opts = [pattern: pattern] ++ opts
    rule = Rule.new(name: :reads, source: Pattern, policy: :ceiling, tier: :hard, opts: opts)

    ctx = %Context{
      root: dir,
      config: %Config{root: dir},
      rule: rule,
      cache_dir: Path.join(dir, "_build/debt_ceiling"),
      today: ~D[2026-12-23],
      files: ["lib/a.ex"]
    }

    assert {:ok, findings} = Pattern.findings(ctx, opts)
    Enum.map(findings, & &1.line)
  end

  describe "the names that read as variables in a quoted pattern" do
    test "__MODULE__ matches __MODULE__ and an alias of the enclosing module, nothing else", %{
      tmp_dir: dir
    } do
      source = """
      defmodule Shop.Tenant do
        alias Shop.Tenant, as: T
        def own, do: Application.get_env(:shop, __MODULE__)
        def other, do: Application.get_env(:shop, :other)
        def alias_of, do: Application.get_env(:shop, T)
        def full, do: Application.get_env(:shop, Shop.Tenant)
        def sibling, do: Application.get_env(:shop, Shop.Other)
        def var(mod), do: Application.get_env(:shop, mod)
      end
      """

      pattern = {:match, quote(do: Application.get_env(_, __MODULE__))}
      assert lines(dir, source, pattern) == [3, 5, 6]
    end

    test "__MODULE__ outside a module matches only itself", %{tmp_dir: dir} do
      source = """
      Application.get_env(:shop, __MODULE__)
      Application.get_env(:shop, Shop.Tenant)
      """

      pattern = {:match, quote(do: Application.get_env(_, __MODULE__))}
      assert lines(dir, source, pattern) == [1]
    end

    test "a module under __MODULE__ in the pattern is that module in the source", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: Application.get_env(:shop, Shop.Sub)
        def b, do: Application.get_env(:shop, __MODULE__.Sub)
        def c, do: Application.get_env(:shop, Shop)
        def d, do: Application.get_env(:shop, Other.Sub)
      end
      """

      pattern = {:match, quote(do: Application.get_env(_, __MODULE__.Sub))}
      assert lines(dir, source, pattern) == [2, 3]
    end

    test "__ENV__, __DIR__, __CALLER__ and __STACKTRACE__ match only themselves", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: f(__ENV__)
        def b, do: f(__DIR__)
        def c, do: f(__CALLER__)
        def d, do: f(__STACKTRACE__)
        def e, do: f(:other)
        def g(x), do: f(x)
      end
      """

      assert lines(dir, source, {:match, quote(do: f(__ENV__))}) == [2]
      assert lines(dir, source, {:match, quote(do: f(__DIR__))}) == [3]
      assert lines(dir, source, {:match, quote(do: f(__CALLER__))}) == [4]
      assert lines(dir, source, {:match, quote(do: f(__STACKTRACE__))}) == [5]
      assert lines(dir, source, {:match, quote(do: f(_))}) == [2, 3, 4, 5, 6, 7]
    end

    test "a special form inside a larger pattern is still itself", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: f(__ENV__.file)
        def b, do: f(other.file)
      end
      """

      assert lines(dir, source, {:match, quote(do: f(__ENV__.file))}) == [2]
    end
  end

  describe "other quoted forms" do
    test "a variable, a pinned variable and a capture argument", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a(x), do: Enum.map(x, &fun(&1))
        def b(x), do: Enum.map(x, &fun(&2))
        def c(x), do: Enum.map(x, fn y -> fun(y) end)
        def d(x, y), do: x = ^y
      end
      """

      assert lines(dir, source, {:match, quote(do: fun(&1))}) == [2]
      assert lines(dir, source, {:match, quote(do: _ = ^y)}) == [5]
    end

    test "x.y and x.y() are one node", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a(m), do: m.name
        def b(m), do: m.name()
        def c(m), do: m.other
      end
      """

      assert lines(dir, source, {:match, quote(do: x.name)}) == [2, 3]
      assert lines(dir, source, {:match, quote(do: x.name())}) == [2, 3]
    end

    test "%{} matches any map and a map with some keys matches maps with those keys", %{
      tmp_dir: dir
    } do
      source = """
      defmodule Shop do
        def a, do: f(%{})
        def b, do: f(%{a: 1})
        def c, do: f(%{a: 1, b: 2})
        def d, do: f(%{b: 2})
        def e(m), do: f(%{m | a: 1})
        def g, do: f(%Shop{a: 1})
        def h, do: f([a: 1])
      end
      """

      assert lines(dir, source, {:match, quote(do: f(%{}))}) == [2, 3, 4, 5]
      assert lines(dir, source, {:match, quote(do: f(%{a: 1}))}) == [3, 4]
      assert lines(dir, source, {:match, quote(do: f(%{a: _}))}) == [3, 4]
      assert lines(dir, source, {:match, quote(do: f(%{a: 1, b: _}))}) == [4]
      assert lines(dir, source, {:match, quote(do: f(%Shop{}))}) == [7]
    end

    test "... as the last argument matches any other arguments, none included", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: Repo.query("q")
        def b, do: Repo.query("q", [])
        def c, do: Repo.query("q", [], [])
        def d, do: Repo.query()
        def e, do: Repo.other("q")
      end
      """

      assert lines(dir, source, {:match, quote(do: Repo.query(...))}) == [2, 3, 4, 5]
      assert lines(dir, source, {:match, quote(do: Repo.query("q", ...))}) == [2, 3, 4]
    end

    test "... anywhere but last in its list is refused" do
      assert {:error, message} = Pattern.validate_opts(pattern: {:match, quote(do: f(..., 1))})
      assert message =~ "..."
      assert message =~ "last"
    end
  end
end
