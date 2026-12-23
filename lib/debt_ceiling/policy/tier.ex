defmodule DebtCeiling.Policy.Tier do
  @moduledoc false
  # Maps a rule's tier and whether it was violated to an outcome status.
  #
  # A violation is `:fail` for a hard rule, `:review` for a reviewed rule and `:pass` for an advisory rule.

  @doc """
  The status for `tier` given whether the rule was violated.

      iex> DebtCeiling.Policy.Tier.status(:hard, true)
      :fail
      iex> DebtCeiling.Policy.Tier.status(:advisory, true)
      :pass
  """
  @spec status(DebtCeiling.Rule.tier(), boolean()) :: :pass | :review | :fail
  def status(_tier, false), do: :pass
  def status(:hard, true), do: :fail
  def status(:reviewed, true), do: :review
  def status(:advisory, true), do: :pass
end
