defmodule DebtCeiling.Test.UmbrellaCase do
  @moduledoc false
  # Tests of the compiler in throwaway umbrellas with a `mix` of their own. App `front` depends on app
  # `back`, so `back` is always compiled first. A test gets an empty `tmp_dir`, the functions below, and
  # the attributes.

  use ExUnit.CaseTemplate

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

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
  @remedy " If it stays undecided, add the :debt_ceiling compiler and the tracer to that app."
  @tag_row ["apps/back/lib/pricing.ex", "(tag)", @callee]
  @front_row ["apps/front/lib/orders.ex", "Front.Orders.total/1", @callee]

  # App `attic` calls app `vault`, which it does not declare and which is compiled last.
  @last @shared <> ", deps: [{:attic, in_umbrella: true}, {:front, in_umbrella: true}]"
  @attic """
  defmodule Attic do
    @compile {:no_warn_undefined, [Old, Vault]}
    def run, do: Old.go()
  end
  """

  using do
    quote do
      import DebtCeiling.Test.MixProject
      import DebtCeiling.Test.UmbrellaCase

      setup {DebtCeiling.Test.TmpDir, :unique}

      @shared unquote(@shared)
      @untagged unquote(@untagged)
      @tagged unquote(@tagged)
      @caller unquote(@caller)
      @callee unquote(@callee)
      @remedy unquote(@remedy)
      @tag_row unquote(@tag_row)
      @front_row unquote(@front_row)
      @last unquote(@last)
      @attic unquote(@attic)
    end
  end

  def umbrella(dir, files) do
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

  def baseline(dir, rows),
    do: :ok = Baseline.write(dir, %Baseline{rule: :debt_calls, rows: Map.new(rows)})

  def compile(dir, args \\ []) do
    {output, status} = mix(dir, ["compile" | args])
    {status, debt_lines(output), output}
  end
end
