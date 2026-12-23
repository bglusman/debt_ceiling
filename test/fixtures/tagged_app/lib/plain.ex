defmodule DebtCeiling.Fixtures.Tagged.Plain do
  @moduledoc "No debt here."

  def get, do: :ok

  def optional(a \\ 1), do: a
end
