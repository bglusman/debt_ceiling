defmodule DebtCeiling.Sources.PatternIndirectTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}
  alias DebtCeiling.Sources.Pattern

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp found(dir, source, pattern) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), source)
    opts = [pattern: pattern]
    rule = Rule.new(name: :calls, source: Pattern, policy: :ceiling, tier: :hard, opts: opts)

    ctx = %Context{
      root: dir,
      config: %Config{root: dir},
      rule: rule,
      cache_dir: Path.join(dir, "_build/debt_ceiling"),
      today: ~D[2026-12-23],
      files: ["lib/a.ex"]
    }

    assert {:ok, findings} = Pattern.findings(ctx, opts)
    Enum.map(findings, &{&1.line, &1.scope})
  end

  defp lines(dir, source, pattern), do: dir |> found(source, pattern) |> Enum.map(&elem(&1, 0))

  describe "apply/3 and Function.capture/3" do
    @source """
    defmodule Shop do
      alias Shop.Tenant, as: T
      def a, do: apply(Shop.Tenant, :key, [])
      def b, do: Kernel.apply(T, :key, [1])
      def c, do: :erlang.apply(Shop.Tenant, :key, [1, 2])
      def d, do: Shop.Tenant |> apply(:key, [1])
      def e, do: Function.capture(Shop.Tenant, :key, 1)
      def f, do: apply(Shop.Tenant, :other, [])
      def g, do: apply(Shop.Other, :key, [])
      def h(mod), do: apply(mod, :key, [])
      def i(args), do: apply(Shop.Tenant, :key, args)
      def j(rest), do: apply(Shop.Tenant, :key, [1 | rest])
      def k(fun), do: apply(Shop.Tenant, fun, [])
      def l, do: apply(:"Elixir.Shop.Tenant", :key, [])
      def m, do: Shop.Tenant.key()
    end
    """

    test "counts a call with a literal module, function and argument list", %{tmp_dir: dir} do
      assert lines(dir, @source, {:call, Shop.Tenant, :key}) == [3, 4, 5, 6, 7, 14, 15]
    end

    test "an arity counts the length of the list, or the capture's arity", %{tmp_dir: dir} do
      assert lines(dir, @source, {:call, Shop.Tenant, :key, 0}) == [3, 14, 15]
      assert lines(dir, @source, {:call, Shop.Tenant, :key, 1}) == [4, 6, 7]
      assert lines(dir, @source, {:call, Shop.Tenant, :key, 2}) == [5]
    end

    test "a list of names and :any", %{tmp_dir: dir} do
      assert lines(dir, @source, {:call, Shop.Tenant, [:other]}) == [8]
      assert lines(dir, @source, {:call, Shop.Tenant, :any}) == [3, 4, 5, 6, 7, 8, 14, 15]
    end

    test "the call is in the function that makes it", %{tmp_dir: dir} do
      assert [{3, {Shop, :a, 0}} | _] = found(dir, @source, {:call, Shop.Tenant, :key})
    end

    test "a module that is not a literal, or an unknown list length, is not counted", %{
      tmp_dir: dir
    } do
      # Lines 10 to 13 of the source: a variable module, a variable list, a list with a tail and a
      # variable function.
      assert lines(dir, @source, {:call, Shop.Tenant, :any}) |> Enum.filter(&(&1 in 10..13)) == []
    end

    test "apply/3 that is not Kernel's is not counted", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        import Kernel, except: [apply: 3]
        def apply(m, f, a), do: {m, f, a}
        def a, do: apply(Shop.Tenant, :key, [])
        def b, do: Other.apply(Shop.Tenant, :key, [])
      end
      """

      assert lines(dir, source, {:call, Shop.Tenant, :key}) == []
    end

    test "apply's own pattern counts the apply call, as before", %{tmp_dir: dir} do
      assert lines(dir, @source, {:call, Kernel, :apply}) == [3, 4, 6, 8, 9, 10, 11, 12, 13, 14]
    end

    test "__MODULE__ is the module", %{tmp_dir: dir} do
      source = """
      defmodule Shop.Tenant do
        def a, do: apply(__MODULE__, :key, [])
      end
      """

      assert lines(dir, source, {:call, Shop.Tenant, :key}) == [2]
    end
  end

  describe "defdelegate" do
    @delegates """
    defmodule Shop do
      alias Shop.Tenant, as: T
      defdelegate key(), to: Shop.Tenant
      defdelegate name(a), to: T, as: :full_name
      defdelegate other(a, b), to: Shop.Other
      defdelegate dyn(a), to: Shop.Tenant, as: :key
      defdelegate erl(a), to: :ets, as: :lookup
    end
    """

    test "counts the function it delegates to, under its own name or as:", %{tmp_dir: dir} do
      assert lines(dir, @delegates, {:call, Shop.Tenant, :key}) == [3, 6]
      assert lines(dir, @delegates, {:call, Shop.Tenant, :full_name}) == [4]
      assert lines(dir, @delegates, {:call, Shop.Tenant, :name}) == []
      assert lines(dir, @delegates, {:call, :ets, :lookup}) == [7]
    end

    test "the arity is the delegating function's", %{tmp_dir: dir} do
      assert lines(dir, @delegates, {:call, Shop.Tenant, :full_name, 1}) == [4]
      assert lines(dir, @delegates, {:call, Shop.Tenant, :full_name, 2}) == []
      assert lines(dir, @delegates, {:call, Shop.Tenant, :key, 0}) == [3]
      assert lines(dir, @delegates, {:call, Shop.Tenant, :key, 1}) == [6]
    end

    test "the finding is in the delegating function", %{tmp_dir: dir} do
      assert [{3, {Shop, :key, 0}}] == found(dir, @delegates, {:call, Shop.Tenant, :key, 0})
    end

    test "a delegate to a module that is not a literal is not counted", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        defdelegate key(), to: unquote(Shop.Tenant)
        defdelegate other(), to: @target
      end
      """

      assert lines(dir, source, {:call, Shop.Tenant, :any}) == []
    end

    test "to: __MODULE__ is the module itself", %{tmp_dir: dir} do
      source = """
      defmodule Shop.Tenant do
        defdelegate key(a), to: __MODULE__, as: :own
      end
      """

      assert lines(dir, source, {:call, Shop.Tenant, :own}) == [2]
    end
  end
end
