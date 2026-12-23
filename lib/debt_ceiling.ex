defmodule DebtCeiling do
  @moduledoc """
  A ratchet for technical debt: for each rule, debt may fall but never rise.

  Rules live in `.debt_ceiling.exs` (see `DebtCeiling.Config` and the README) and run with
  `mix debt_ceiling`; `DebtCeiling.Runner` runs them from code. `DebtCeiling.Source` is the plugin
  contract, and `DebtCeiling.Finding` the unit of debt the rest of the package works with.

  ## Git

  `--base` and ledger rules run git. If git is not on the `PATH`, set the executable (a name or a
  path):

      config :debt_ceiling, git_executable: "/opt/bin/git"

  Reading files from git goes through a POSIX `sh`, so Windows is not supported in 0.1.
  """
end
