# Holds this file back so that `waiting.ex`, which needs the module, suspends until it is defined.
Process.sleep(300)

defmodule DebtCeiling.Fixtures.Traced.Slow do
  @moduledoc false

  defmacro __using__(_opts), do: quote(do: :ok)

  def fun(x), do: x
end
