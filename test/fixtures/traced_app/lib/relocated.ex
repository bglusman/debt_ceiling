defmodule DebtCeiling.Fixtures.Traced.Relocated do
  @moduledoc "Functions whose location is another file, as templates are embedded."

  use DebtCeiling.Fixtures.Traced.Keeper
  alias DebtCeiling.Fixtures.Traced.Target

  # A struct in module-body code: not counted (a documented blind spot).
  @default %Target{a: 1}

  def before, do: {Target.fun(1), @default}

  @file "templates/page.eex"
  def template, do: Target.fun(2)
end
