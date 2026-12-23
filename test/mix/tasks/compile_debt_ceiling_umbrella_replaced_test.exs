defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaReplacedTest do
  # What an app or package that is gone leaves in `_build`.
  use DebtCeiling.Test.UmbrellaCase, async: true

  # Mix leaves the compiled modules of a package or app that is gone in `_build`.
  describe "a package or an app that was replaced" do
    @go_tagged "defmodule Legacy do\n  @doc debt: [strict: true, reason: \"old\"]\n  def go, do: :ok\nend\n"
    @go_untagged "defmodule Legacy do\n  def go, do: :ok\nend\n"

    defp package(name, source) do
      %{
        "#{name}/mix.exs" => """
        defmodule #{Macro.camelize(name)}.MixProject do
          use Mix.Project
          def project, do: [app: :#{name}, version: "0.1.0", prune_code_paths: false]
        end
        """,
        "#{name}/lib/legacy.ex" => source
      }
    end

    defp package_dep(name), do: @shared <> ~s(, deps: [{:#{name}, path: "../../#{name}"}])

    defp calls(module, count) do
      functions = for n <- 1..count//1, do: "  def run#{n}, do: Legacy.go()\n"
      "defmodule #{module} do\n  @compile {:no_warn_undefined, Legacy}\n#{functions}end\n"
    end

    test "does not judge the calls of an app that does not declare it", %{tmp_dir: dir} do
      umbrella(dir, Map.merge(package("aold", @go_tagged), package("zfork", @go_untagged)))

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("aold")),
        "apps/front/mix.exs" => mix_exs(:front, @shared),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 1)
      })

      legacy_rows = [
        {["aold/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1},
        {["apps/front/lib/orders.ex", "Front.Orders.run1/0", "Legacy.go/0"], 1}
      ]

      baseline(dir, [{@tag_row, 1} | legacy_rows])
      assert {0, _, _} = compile(dir)

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("zfork")),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 3)
      })

      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
      assert File.dir?(Path.join(dir, "_build/dev/lib/aold"))

      # Nor without a ceiling, and nor from nothing.
      baseline(dir, [{@tag_row, 1}])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
      File.rm_rf!(Path.join(dir, "_build"))
      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
    end

    test "does not judge a call after an app was renamed", %{tmp_dir: dir} do
      umbrella(dir, %{
        "apps/attic/mix.exs" => mix_exs(:attic, @shared),
        "apps/attic/lib/attic.ex" => calls("Attic", 0),
        "apps/vault/mix.exs" => mix_exs(:vault, @last),
        "apps/vault/lib/legacy.ex" => @go_tagged
      })

      baseline(dir, [
        {@tag_row, 1},
        {@front_row, 1},
        {["apps/vault/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)
      File.rename!(Path.join(dir, "apps/vault"), Path.join(dir, "apps/crypt"))

      write(dir, %{
        "apps/crypt/mix.exs" => mix_exs(:crypt, @last),
        "apps/crypt/lib/legacy.ex" => @go_untagged,
        "apps/attic/lib/attic.ex" => calls("Attic", 2)
      })

      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
      assert File.dir?(Path.join(dir, "_build/dev/lib/vault"))
      File.rm_rf!(Path.join(dir, "_build"))
      assert {0, ["debt: 1 known" <> _], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "does not settle the pending call of an app that declares its successor", %{tmp_dir: dir} do
      umbrella(dir, Map.merge(package("aold", @go_untagged), package("znew", @go_tagged)))

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("aold")),
        "apps/back/lib/run.ex" => calls("Back.Run", 0),
        "apps/xx/mix.exs" => mix_exs(:xx, @shared),
        "apps/xx/lib/xx.ex" => "defmodule Xx do\nend\n",
        "apps/front/mix.exs" => mix_exs(:front, @shared <> ", deps: [{:xx, in_umbrella: true}]"),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 1)
      })

      baseline(dir, [
        {@tag_row, 1},
        {["znew/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1},
        {["apps/front/lib/orders.ex", "Front.Orders.run1/0", "Legacy.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("znew")),
        "apps/back/lib/run.ex" => calls("Back.Run", 1),
        "apps/front/lib/orders.ex" => "# Changed.\n" <> calls("Front.Orders", 1)
      })

      new = "debt: Back.Run.run1/0 now calls Legacy.go/0 (old).\n  "
      raised = new <> "This raises its ceiling 2 -> 3 (the tag counts as one)."

      assert {1,
              [
                "debt: Back.Run.run1/0 now calls Legacy.go/0 (old).\n  Whether" <> _,
                ^raised,
                _failed
              ], output} =
               compile(dir, ["--warnings-as-errors"])

      assert output =~ ~r/==> back.*==> front/s
      assert File.dir?(Path.join(dir, "_build/dev/lib/aold"))
      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end
  end
end
