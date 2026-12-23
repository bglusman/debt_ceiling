defmodule DebtCeiling.Test.DebtTagsCase do
  @moduledoc false
  # Tests of `mix debt_ceiling` with a `:debt_tags` rule, on throwaway projects with a `mix` of their own.
  # A test gets an empty `tmp_dir`, the functions below, and the attributes: sources (`@pricing`, `@orders`),
  # the config (`@rule`), the names of the tagged functions, and rows of the baseline of `shop/2`.

  use ExUnit.CaseTemplate

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  @pricing """
  defmodule Shop.Pricing do
    @doc debt: [reason: "pricing v1", instead: "Shop.Pricing.quote/2"]
    def compute(a, b \\\\ 1), do: a * b

    @doc debt: [reason: "rounds twice"]
    def round(a), do: a

    def quote(a, b), do: a * b
  end
  """

  @orders """
  defmodule Shop.Orders do
    def total(x), do: Shop.Pricing.compute(x, 2)
    def tax(x), do: Shop.Pricing.compute(x)
  end
  """

  @rule "[rules: [debt_calls: [source: :debt_tags]]]"

  @compute "Shop.Pricing.compute/2"
  @round "Shop.Pricing.round/1"
  @compute_tag {["lib/pricing.ex", "(tag)", @compute], 0}
  @round_tag {["lib/pricing.ex", "(tag)", @round], 0}
  @total {["lib/orders.ex", "Shop.Orders.total/1", @compute], 1}
  @tax {["lib/orders.ex", "Shop.Orders.tax/1", @compute], 1}

  using do
    quote do
      import DebtCeiling.Test.MixProject
      import DebtCeiling.Test.DebtTagsCase

      setup {DebtCeiling.Test.TmpDir, :unique}

      @pricing unquote(@pricing)
      @orders unquote(@orders)
      @rule unquote(@rule)
      @compute unquote(@compute)
      @round unquote(@round)
      @compute_tag unquote(Macro.escape(@compute_tag))
      @round_tag unquote(Macro.escape(@round_tag))
      @total unquote(Macro.escape(@total))
      @tax unquote(Macro.escape(@tax))
    end
  end

  def shop(dir, files \\ %{}) do
    defaults = %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => @rule,
      "lib/pricing.ex" => @pricing,
      "lib/orders.ex" => @orders,
      # A file without a module has a record too.
      "lib/empty.ex" => "# Nothing here.\n"
    }

    write(dir, Map.merge(defaults, files))
  end

  def debt(dir, args \\ [], mix_env \\ nil), do: run(dir, ["debt_ceiling" | args], mix_env)

  def run(dir, args, mix_env \\ nil) do
    {output, status} = mix(dir, args, mix_env)
    {status, output}
  end

  def rows(dir) do
    {:ok, %Baseline{rows: rows}} = Baseline.read(dir, :debt_calls)
    rows
  end

  def calls_dir(dir, env \\ "dev"), do: Path.join(dir, "_build/#{env}/debt_ceiling/calls")

  # Compiles of the project itself, a forced one included.
  def compiles(output), do: length(Regex.scan(~r/^Compiling \d+ files? \(\.ex\)/m, output))
end
