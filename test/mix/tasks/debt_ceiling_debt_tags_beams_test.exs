defmodule Mix.Tasks.DebtCeiling.DebtTagsBeamsTest do
  # A `.beam` that has gone from the build is not a tag that was removed: the tags are read from the
  # beams, so a count made without one would lower the baseline.
  use DebtCeiling.Test.DebtTagsCase, async: true

  defp beam(dir, module), do: Path.join(dir, "_build/dev/lib/shop/ebin/Elixir.#{module}.beam")

  describe "a deleted beam of the project's own" do
    setup %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)
      %{rows: rows(dir)}
    end

    test "is compiled again, and the count is the same", %{tmp_dir: dir} = ctx do
      File.rm!(beam(dir, "Shop.Pricing"))

      assert {0, output} = debt(dir, ["--check"])
      assert compiles(output) == 1
      assert output =~ "compiling again with --force"
      refute output =~ "gone"
      assert rows(dir) == ctx.rows
      assert File.regular?(beam(dir, "Shop.Pricing"))

      assert {0, output} = debt(dir, ["--check"])
      assert compiles(output) == 0
    end

    test "so is a missing ebin directory", %{tmp_dir: dir} = ctx do
      File.rm_rf!(Path.dirname(beam(dir, "Shop.Pricing")))

      assert {0, output} = debt(dir)
      refute output =~ "gone"
      assert rows(dir) == ctx.rows
    end

    test "a module a file stopped defining, and one made with Module.create, do not force a compile",
         %{tmp_dir: dir} = ctx do
      write(dir, %{
        "lib/two.ex" => """
        defmodule Shop.One do
        end

        defmodule Shop.Two do
        end

        Module.create(Shop.Made, quote(do: def(a, do: 1)), __ENV__)
        """
      })

      assert {0, _} = debt(dir)
      assert {0, output} = debt(dir)
      assert compiles(output) == 0

      write(dir, %{"lib/two.ex" => "defmodule Shop.One do\nend\n"})
      assert {0, output} = debt(dir)
      assert compiles(output) == 1
      assert {0, output} = debt(dir)
      assert compiles(output) == 0
      assert rows(dir) == ctx.rows
    end

    test "a protocol, consolidated in a directory of its own, does not force a compile",
         %{tmp_dir: dir} do
      write(dir, %{
        "mix.exs" =>
          String.replace(
            mix_exs(:shop),
            "consolidate_protocols: false",
            "consolidate_protocols: true"
          ),
        "lib/size.ex" => """
        defprotocol Shop.Size do
          def of(value)
        end

        defimpl Shop.Size, for: List do
          def of(list), do: length(list)
        end
        """
      })

      assert {0, _} = debt(dir)
      assert {0, output} = debt(dir)
      assert compiles(output) == 0
    end
  end

  describe "a deleted beam of a dependency" do
    @depx """
    defmodule Depx do
      @doc debt: [reason: "v1"]
      def old(x), do: x
    end
    """

    @package """
    defmodule Depx.MixProject do
      use Mix.Project
      def project, do: [app: :depx, version: "0.1.0"]
    end
    """

    setup %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, deps: [{:depx, path: "vendor/depx"}])),
        "vendor/depx/mix.exs" => @package,
        "vendor/depx/lib/depx.ex" => @depx,
        "lib/use.ex" => "defmodule Shop.Use do\n  def f(x), do: Depx.old(x)\nend\n"
      })

      assert {0, _} = debt(dir)
      %{rows: rows(dir)}
    end

    test "is an error while its tag is called, not a tag that is gone", %{tmp_dir: dir} = ctx do
      assert ctx.rows[["lib/use.ex", "Shop.Use.f/1", "Depx.old/1"]] == 1
      File.rm!(Path.join(dir, "_build/dev/lib/depx/ebin/Elixir.Depx.beam"))

      for args <- [[], ["--check"]] do
        assert {1, output} = debt(dir, args)
        assert output =~ "FAIL debt_calls: error"
        assert output =~ "the .beam of Depx is missing"
        refute output =~ "gone"
      end

      assert rows(dir) == ctx.rows
    end

    test "is no error once nothing calls it", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "_build/dev/lib/depx/ebin/Elixir.Depx.beam"))
      write(dir, %{"lib/use.ex" => "defmodule Shop.Use do\n  def f(x), do: x\nend\n"})

      assert {0, output} = debt(dir)
      assert output =~ "gone Depx.old/1"
    end
  end
end
