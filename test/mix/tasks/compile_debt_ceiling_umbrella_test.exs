defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaTest do
  # Compiles throwaway umbrellas with a `mix` of their own. App `front` depends on app `back`, so `back`
  # is always compiled first.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  setup {DebtCeiling.Test.TmpDir, :unique}

  @shared ~s(, build_path: "../../_build",) <>
            ~s( deps_path: "../../deps", lockfile: "../../mix.lock")

  @untagged """
  defmodule Back.Pricing do
    def compute(a, b), do: a * b
  end
  """

  @tagged String.replace(@untagged, "  def", "  @doc debt: [reason: \"v1\"]\n  def",
            global: false
          )

  @caller """
  defmodule Front.Orders do
    def total(x), do: Back.Pricing.compute(x, 2)
  end
  """

  @callee "Back.Pricing.compute/2"
  @tag_row ["apps/back/lib/pricing.ex", "(tag)", @callee]
  @front_row ["apps/front/lib/orders.ex", "Front.Orders.total/1", @callee]

  defp umbrella(dir, files) do
    write(
      dir,
      Map.merge(
        %{
          "mix.exs" => """
          defmodule Umbrella.MixProject do
            use Mix.Project
            def project, do: [apps_path: "apps", version: "0.1.0", deps: []]
          end
          """,
          ".debt_ceiling.exs" => "[]",
          "apps/back/mix.exs" => mix_exs(:back, @shared),
          "apps/front/mix.exs" =>
            mix_exs(:front, @shared <> ", deps: [{:back, in_umbrella: true}]"),
          "apps/back/lib/pricing.ex" => @tagged,
          "apps/front/lib/orders.ex" => @caller
        },
        files
      )
    )
  end

  defp baseline(dir, rows),
    do: :ok = Baseline.write(dir, %Baseline{rule: :debt_calls, rows: Map.new(rows)})

  defp compile(dir, args \\ []) do
    {output, status} = mix(dir, ["compile" | args])
    {status, debt_lines(output), output}
  end

  test "a tag added to one app finds the calls in another that did not change", %{tmp_dir: dir} do
    umbrella(dir, %{"apps/back/lib/pricing.ex" => @untagged})
    assert {0, [], _} = compile(dir)

    write(dir, %{"apps/back/lib/pricing.ex" => @tagged})
    assert {0, [line], _} = compile(dir)

    assert line =~
             "debt: #{@callee} is tagged as debt (v1) and has no ceiling yet: 1 call site in front"

    # The files and rows are relative to the umbrella's root, from an app's directory too.
    baseline(dir, [{@tag_row, 1}])

    raised =
      "debt: Front.Orders.total/1 now calls #{@callee} (v1).\n  This raises its ceiling 1 -> 2."

    assert {0, [^raised], _} = compile(dir)
    assert {0, [^raised], _} = compile(Path.join(dir, "apps/front"))

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, [], _} = compile(dir)
  end

  test "the ceiling is the whole umbrella's, also before the other apps are compiled", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/report.ex" => """
      defmodule Back.Report do
        def sum(x), do: Back.Pricing.compute(x, 2)
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])

    raised =
      "debt: Back.Report.sum/1 now calls #{@callee} (v1).\n  This raises its ceiling 2 -> 3."

    assert {0, [^raised, "debt: 1 known call site" <> _], _} = compile(dir)
    assert {0, [^raised], _} = compile(dir)
  end

  test "a strict call moved to an app compiled earlier does not fail the compile", %{tmp_dir: dir} do
    strict = String.replace(@tagged, "[reason", "[strict: true, reason")
    umbrella(dir, %{"apps/back/lib/pricing.ex" => strict})
    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, _, _} = compile(dir)

    write(dir, %{
      "apps/front/lib/orders.ex" => "defmodule Front.Orders do\nend\n",
      "apps/back/lib/report.ex" => String.replace(@caller, "Front.Orders", "Back.Report")
    })

    assert {0, [line], _} = compile(dir, ["--warnings-as-errors"])
    assert line =~ "debt: Back.Report.total/1 now calls"
    assert line =~ "Its ceiling of 2 holds"
  end

  test "a config naming a source of an app not compiled yet is not a problem", %{tmp_dir: dir} do
    umbrella(dir, %{
      ".debt_ceiling.exs" => "[rules: [own: [source: Front.Source, policy: :signal]]]",
      "apps/front/lib/source.ex" => """
      defmodule Front.Source do
        def findings(_ctx, _opts), do: {:ok, []}
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
  end

  test "an app without docs fails, also when only an app that calls it has the compiler", %{
    tmp_dir: dir
  } do
    no_docs = mix_exs(:back, @shared, ", docs: false")
    umbrella(dir, %{"apps/back/mix.exs" => no_docs})
    assert {1, ["debt: docs are disabled for back; debt tags cannot be read"], _} = compile(dir)

    write(dir, %{"apps/back/mix.exs" => String.replace(no_docs, " ++ [:debt_ceiling]", "")})
    assert {1, ["debt: docs are missing for Back.Pricing in back; " <> _], _} = compile(dir)
  end
end
