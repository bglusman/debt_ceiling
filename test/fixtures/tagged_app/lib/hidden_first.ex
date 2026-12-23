defmodule DebtCeiling.Fixtures.Tagged.HiddenFirst do
  @moduledoc false
  @moduledoc debt: [reason: "hidden module, false first"]

  def get, do: :ok
end
