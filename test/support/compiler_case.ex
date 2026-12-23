defmodule DebtCeiling.Test.CompilerCase do
  @moduledoc false
  # Tests of the compiler in one app: each compiles a throwaway project with a `mix` of its own, so it
  # shares no state. A test gets an empty `tmp_dir`, the functions below, and the attributes.

  use ExUnit.CaseTemplate

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  @pricing """
  defmodule Shop.Pricing do
    @doc debt: [reason: "pricing v1", instead: "Shop.Pricing.quote/2", until: ~D[2999-06-30]]
    def compute(a, b), do: a * b
    def quote(a, b), do: a * b
  end
  """

  @orders """
  defmodule Shop.Orders do
    def total(x), do: Shop.Pricing.compute(x, 2)
  end
  """

  @tag_row ["lib/pricing.ex", "(tag)", "Shop.Pricing.compute/2"]
  @total_row ["lib/orders.ex", "Shop.Orders.total/1", "Shop.Pricing.compute/2"]

  using do
    quote do
      import DebtCeiling.Test.MixProject
      import DebtCeiling.Test.CompilerCase

      setup {DebtCeiling.Test.TmpDir, :unique}

      @pricing unquote(@pricing)
      @orders unquote(@orders)
      @tag_row unquote(@tag_row)
      @total_row unquote(@total_row)
    end
  end

  def shop(dir, files \\ %{}) do
    defaults = %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => "[]",
      "lib/pricing.ex" => @pricing,
      "lib/orders.ex" => @orders
    }

    write(dir, Map.merge(defaults, files))
  end

  def baseline(dir, rows, rule \\ :debt_calls),
    do: :ok = Baseline.write(dir, %Baseline{rule: rule, rows: Map.new(rows)})

  def compile(dir, args \\ [], mix_env \\ nil) do
    {output, status} = mix(dir, ["compile" | args], mix_env)
    {status, debt_lines(output), output}
  end

  def strict(source), do: String.replace(source, "debt: [", "debt: [strict: true, ")

  def with_new_call do
    """
    defmodule Shop.Orders do
      def total(x), do: Shop.Pricing.compute(x, 2)
      def tax(x), do: Shop.Pricing.compute(x, 3)
    end
    """
  end
end
