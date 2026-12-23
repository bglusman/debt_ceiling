defmodule DebtCeiling.Fixtures.Traced.Keeper do
  @moduledoc "Injects a definition that keeps this file as its location."

  defmacro __using__(_opts) do
    quote location: :keep do
      def kept_def, do: DebtCeiling.Fixtures.Traced.Target.fun(:kept_def)
    end
  end
end
