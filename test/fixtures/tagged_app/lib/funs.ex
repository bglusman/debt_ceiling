defmodule DebtCeiling.Fixtures.Tagged.Funs do
  @moduledoc "Functions and macros tagged as debt."

  @doc debt: [
         reason: "pricing v1",
         instead: "MyApp.Pricing.quote/2",
         until: ~D[2027-06-30],
         strict: true,
         on_due: :fail
       ]
  def compute(product, market), do: {product, market}

  @doc debt: [reason: "defaults"]
  def defaults(a, b \\ 1, c \\ 2), do: {a, b, c}

  @doc false
  @doc debt: [reason: "hidden first"]
  def hidden_first, do: :ok

  @doc debt: [reason: "hidden last"]
  @doc false
  def hidden_last, do: :ok

  @doc debt: [reason: "macro debt"]
  defmacro legacy_macro(x), do: x

  @doc "Not debt."
  def plain, do: :ok

  @doc debt: [untill: ~D[2027-01-01]]
  def typo, do: :ok

  @doc debt: [reason: "module instead", instead: Some.Module]
  def module_instead, do: :ok

  @doc debt: "not a keyword list"
  def not_keyword, do: :ok
end
