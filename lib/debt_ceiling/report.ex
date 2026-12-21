defmodule DebtCeiling.Report do
  @moduledoc """
  The result of one run: an outcome per rule, the rule lifecycle against the base side, the baselines
  written and notes about the run itself.

  `base` is `%{ref, commit, mode, behind?}` when the run compared with a base side, else `nil`.
  `lifecycle` lists the rules that are new (not in the base config, or with no baseline on the base
  side), removed (in the base config only) and changed (same name, different definition). `written`
  holds `{rule, old_total, new_total}` for each baseline file written; `old_total` is `nil` when there was
  no readable file before. `notes` are about the run (a branch behind its base, an unreadable base config),
  not about one rule. `rules` maps each run rule's name to the rule, so a renderer can show its message.
  """

  alias DebtCeiling.Outcome

  @enforce_keys [:root, :mode]
  defstruct [
    :root,
    :mode,
    :base,
    :today,
    outcomes: [],
    rules: %{},
    lifecycle: %{new_rules: [], removed_rules: [], changed_rules: []},
    written: [],
    notes: []
  ]

  @type t :: %__MODULE__{
          root: String.t(),
          mode: :local | :check | :update,
          base:
            %{
              ref: String.t(),
              commit: String.t(),
              mode: :merge_ref | :merge_base,
              behind?: boolean
            }
            | nil,
          outcomes: [Outcome.t()],
          rules: %{atom() => DebtCeiling.Rule.t()},
          lifecycle: %{new_rules: [atom()], removed_rules: [atom()], changed_rules: [atom()]},
          written: [{atom(), non_neg_integer() | nil, non_neg_integer()}],
          notes: [String.t()],
          today: Date.t()
        }

  @doc """
  The process exit status for the report: 1 when any outcome is `:fail`, or, in `:check` mode, when any
  ceiling rule's committed total is above its counted total (an uncommitted fall); otherwise 0.

  A baseline in conflict makes its rule's outcome `:fail`, so it is covered by the first condition.
  """
  @spec exit_status(t()) :: 0 | 1
  def exit_status(%__MODULE__{mode: mode, outcomes: outcomes}) do
    if Enum.any?(outcomes, &(&1.status == :fail or (mode == :check and uncommitted_fall?(&1)))),
      do: 1,
      else: 0
  end

  defp uncommitted_fall?(%Outcome{policy: :ceiling, total: total, baseline_total: committed})
       when is_integer(total) and is_integer(committed),
       do: committed > total

  defp uncommitted_fall?(%Outcome{}), do: false
end
