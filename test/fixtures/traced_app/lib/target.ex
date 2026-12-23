defmodule DebtCeiling.Fixtures.Traced.Target do
  @moduledoc "The module the callers call: a struct, a behaviour, functions and macros."

  defstruct [:a]

  @callback run() :: term()

  def fun(x), do: x

  def defaults(a, b \\ 1, c \\ 2), do: {a, b, c}

  defmacro mac(x), do: quote(do: DebtCeiling.Fixtures.Traced.Target.fun(unquote(x)))

  defmacro kept(x),
    do: quote(location: :keep, do: DebtCeiling.Fixtures.Traced.Target.fun(unquote(x)))

  defmacro generated(x),
    do: quote(generated: true, do: DebtCeiling.Fixtures.Traced.Target.fun(unquote(x)))

  defmacro dynamic(x),
    do: quote(do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [unquote(x)]))

  defmacro dynamic_generated(x),
    do: quote(generated: true, do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [unquote(x)]))

  defmacro __using__(_opts) do
    quote do
      def used, do: DebtCeiling.Fixtures.Traced.Target.fun(:used)
    end
  end
end
