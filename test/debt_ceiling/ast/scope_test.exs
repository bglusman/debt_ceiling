defmodule DebtCeiling.AST.ScopeTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.AST.Scope

  # The env at each call of a function named `probe`, in source order.
  defp probes(source) do
    source
    |> Code.string_to_quoted!()
    |> Scope.walk([], fn
      {:probe, _, []}, env, acc -> [env | acc]
      _node, _env, acc -> acc
    end)
    |> Enum.reverse()
  end

  test "require with as: aliases, plain require does not, and an Erlang module needs as:" do
    [env] =
      probes("""
      defmodule M do
        require Logger, as: Log
        require Integer
        alias :ets, as: Ets
        alias :lists
        probe()
      end
      """)

    assert env.aliases == %{Log => Logger, Ets => :ets}
    assert Scope.expand({:__aliases__, [], [:Ets]}, env) == :ets
  end

  test "a later import of a module replaces the earlier one" do
    [first, second] =
      probes("""
      defmodule M do
        import Enum, only: [map: 2]
        probe()
        import Enum, except: [map: 2]
        probe()
      end
      """)

    assert {Enum, {:only, [map: 2]}} in first.imports
    assert {Enum, {:except, [map: 2]}} in second.imports
    refute {Enum, {:only, [map: 2]}} in second.imports
    assert {Kernel, :all} in second.imports
  end

  test "a function's alias does not leak into the next function" do
    [inside, outside] =
      probes("""
      defmodule M do
        def a do
          alias Foo.Bar
          probe()
        end

        def b(x, y \\\\ 1) when x > y, do: probe()
      end
      """)

    assert inside.aliases == %{Bar => Foo.Bar}
    assert inside.scope == {M, :a, 0}
    assert outside.aliases == %{}
    assert outside.scope == {M, :b, 2}
  end

  test "defmodule __MODULE__.Child joins names without adding an alias" do
    [child, parent] =
      probes("""
      defmodule Parent do
        defmodule __MODULE__.Child do
          probe()
        end

        probe()
      end
      """)

    assert child.module == Parent.Child and child.scope == {Parent.Child, :body}
    assert parent.aliases == %{}
  end

  describe "protocols" do
    test "defprotocol is a module, nested like defmodule" do
      [top, nested, after_nested] =
        probes("""
        defprotocol Proto do
          def f(x)
          probe()
        end

        defmodule Outer do
          defprotocol Inner do
            def g(x), do: probe()
          end

          probe()
        end
        """)

      assert top.module == Proto and top.scope == {Proto, :body}
      assert nested.module == Outer.Inner and nested.scope == {Outer.Inner, :g, 1}
      assert after_nested.scope == {Outer, :body}
      assert after_nested.aliases == %{Inner => Outer.Inner}
    end

    test "defimpl is the protocol joined with the for: module, aliases expanded" do
      [impl, short_form, outer] =
        probes("""
        defmodule Outer do
          alias My.Thing

          defimpl String.Chars, for: Thing do
            def to_string(_), do: probe()
          end

          defimpl Inspect, for: Thing, do: probe()

          probe()
        end
        """)

      assert impl.module == String.Chars.My.Thing
      assert impl.scope == {String.Chars.My.Thing, :to_string, 1}
      assert impl.aliases == %{Thing => My.Thing}
      assert short_form.scope == {Inspect.My.Thing, :body}
      assert outer.scope == {Outer, :body}
    end

    test "defimpl without for: implements for the enclosing module" do
      [impl, outside] =
        probes("""
        defmodule Outer do
          defimpl Enumerable do
            probe()
          end
        end

        defimpl Enumerable do
          probe()
        end
        """)

      assert impl.scope == {Enumerable.Outer, :body}
      assert outside.scope == {Enumerable, :body}
    end

    test "defimpl for a list of modules takes the protocol's name" do
      [impl] =
        probes("""
        defimpl Proto, for: [A, B] do
          probe()
        end
        """)

      assert impl.module == Proto and impl.scope == {Proto, :body}
    end
  end

  test "expand returns nil for what it cannot resolve" do
    env = %{module: nil, aliases: %{}, imports: [], scope: nil}
    assert Scope.expand({:mod, [], nil}, env) == nil
    assert Scope.expand({:__MODULE__, [], nil}, env) == nil
    assert Scope.expand({:__aliases__, [], [{:__MODULE__, [], nil}, :X]}, env) == nil
    assert Scope.expand({:__aliases__, [], [:"Elixir", :Foo]}, env) == Foo
  end
end
