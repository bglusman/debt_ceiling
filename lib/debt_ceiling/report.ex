defmodule DebtCeiling.Report do
  @moduledoc """
  The result of one run: an outcome per rule, the rule lifecycle against the base side, the baselines
  written and notes about the run itself.

  `base` is `%{ref, commit, mode, behind?}` when the run compared with a base side, else `nil`.
  `lifecycle` lists the rules that are new (not in the base config, or with no baseline on the base
  side when the base config cannot be read), removed (in the base config only), changed (same name,
  different definition) and those in the base config whose baseline is missing on the base side
  (`missing_base_baselines`: not new, so the reviewer sees a ceiling the base branch lost).
  `changed_settings` names the top-level `strict:`, `deadlines:` and `debt_tags:` that differ from the base
  side's: the rules on debt tags are then in `changed_rules`. `raised_allowances` names the rules whose
  `allow_rise:` is new or has a higher `to:` than on the base side. Both inform the reviewer and fail
  nothing. `written`
  holds `{rule, old_total, new_total}` for each baseline file written; `old_total` is `nil` when there was
  no readable file before. `notes` are about the run (a branch behind its base, an unreadable base config),
  not about one rule. `rules` maps each run rule's name to the rule, so a renderer can show its message.

  `overdue` lists the debt tags whose `until:` date has passed and that have calls left, those that fail
  the run first, then the oldest. `days` is the number of days since the date, `reason` and `instead` what the tag says, `on_due` what applies (the
  tag's own setting, or the config's), `tag_file` and `tag_line` where the tag is (the line is nil for a
  config tag), and `files` those of the calls. It is empty as well when no rule on `:debt_tags` ran or when
  that rule's `error` says that the calls could not be counted.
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
    lifecycle: %{
      new_rules: [],
      removed_rules: [],
      changed_rules: [],
      missing_base_baselines: [],
      changed_settings: [],
      raised_allowances: []
    },
    overdue: [],
    written: [],
    notes: []
  ]

  @type overdue :: %{
          tag: String.t(),
          tag_file: String.t(),
          tag_line: pos_integer() | nil,
          until: Date.t(),
          days: pos_integer(),
          reason: String.t() | nil,
          instead: String.t() | nil,
          call_sites: pos_integer(),
          files: [String.t()],
          on_due: :warn | :fail
        }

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
          lifecycle: %{
            new_rules: [atom()],
            removed_rules: [atom()],
            changed_rules: [atom()],
            missing_base_baselines: [atom()],
            changed_settings: [atom()],
            raised_allowances: [atom()]
          },
          overdue: [overdue()],
          written: [{atom(), non_neg_integer() | nil, non_neg_integer()}],
          notes: [String.t()],
          today: Date.t()
        }

  @doc """
  The process exit status for the report: 1 when any outcome is `:fail`, otherwise 0.

  The runner decides every failure, including those of `:check` mode (an uncommitted fall, or no
  committed baseline) and a baseline in conflict, so this reads only the statuses.
  """
  @spec exit_status(t()) :: 0 | 1
  def exit_status(%__MODULE__{outcomes: outcomes}) do
    if Enum.any?(outcomes, &(&1.status == :fail)), do: 1, else: 0
  end
end
