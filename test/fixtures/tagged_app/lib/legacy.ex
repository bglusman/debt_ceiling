defmodule DebtCeiling.Fixtures.Tagged.Legacy do
  @moduledoc debt: [reason: "legacy adapter", instead: "Req"]

  def get(url), do: url
end
