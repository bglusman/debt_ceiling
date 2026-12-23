defmodule DebtCeiling.Fixtures.Tagged.HiddenLast do
  @moduledoc debt: [reason: "hidden module, false last"]
  @moduledoc false

  def get, do: :ok
end
