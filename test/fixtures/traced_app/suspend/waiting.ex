defmodule DebtCeiling.Fixtures.Traced.Waiting do
  @moduledoc false

  def before_wait, do: String.upcase("before")

  use DebtCeiling.Fixtures.Traced.Slow

  def after_wait, do: DebtCeiling.Fixtures.Traced.Slow.fun(:after)
end
