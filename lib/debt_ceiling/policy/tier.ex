defmodule DebtCeiling.Policy.Tier do
  @moduledoc false
  # Maps a rule's tier to an outcome status, for a violation and for an error.

  @doc """
  The status for `tier` given whether the rule was violated: `:fail` for a hard rule, `:review` for a
  reviewed rule and `:pass` for an advisory rule.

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

  @doc """
  The status for `tier` when the rule could not be evaluated. It is never `:pass`: nothing was counted.

      iex> DebtCeiling.Policy.Tier.error_status(:hard)
      :fail
      iex> DebtCeiling.Policy.Tier.error_status(:advisory)
      :review
  """
  @spec error_status(DebtCeiling.Rule.tier()) :: :review | :fail
  def error_status(:hard), do: :fail
  def error_status(tier) when tier in [:reviewed, :advisory], do: :review
end
