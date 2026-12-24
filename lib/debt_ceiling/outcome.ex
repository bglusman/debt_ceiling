defmodule DebtCeiling.Outcome do
  @moduledoc """
  The result of running one rule: a status, the counts behind it and any notes.

  Read the fields apart: `status` says pass, review or fail (`:fail` is the only status that makes the run
  exit non-zero); `violation` says the policy found debt beyond its limit, whatever status the tier makes
  of it (an advisory rule's violation is still a `:pass`); `error` says the rule could not be evaluated (a
  source error, or a baseline that is unreadable or in conflict). An outcome with an error is never a
  `:pass`: it is `:fail` for a hard rule and `:review` for any other, or `:fail` whatever the tier when the
  committed baseline is broken or the project does not compile. An evaluation failure never sets
  `violation`, and neither does a `--check` failure that is about the committed file rather than the debt
  (an uncommitted fall or rise, a stale file, or no committed baseline), or a debt tag's missed deadline with `on_due: :fail`,
  which is `:fail` whatever the tier (`:review` in an update). `rose` lists `{key, before, counted}` for each key whose
  count exceeds its row before: the base branch's row when the total rose against the base branch,
  otherwise the committed row.

  `group_notes` are those of `notes` that only restate a group's line (a group that rose, or is new): a
  renderer that lists the groups leaves them out. They stay in `notes`.

  `reasons` says why the rule is not simply passing, for a reader that must not parse `notes`. Any of, in
  this order: `:rise` (a ceiling's count is above the committed baseline or the base branch's),
  `:uncommitted_rise` (a reviewed rule's count is above the committed baseline: under `--check` this
  fails it, as the file is not the count), `:uncommitted_fall` and `:stale_baseline` (the committed
  file's total is above the count, or its rows differ at the same total) and `:no_baseline` (a `--check`
  failure about the committed file: it must be written again, or does not exist), `:overdue` (a debt tag's date is missed, or cannot be read, and the run
  fails or is reviewed for it), `:error` (`error` is set) and `:violation` (a ledger rule has new findings,
  or a signal rule a violating one). It is empty for a rule that passes, and it explains an advisory
  rule's violation too.

  A ceiling rule with `group_by:` gates each group (each value of that key column) on its own total,
  and `groups` lists every group counted or in either baseline, sorted by name (empty for any other
  rule): `baseline_total` is nil when the committed baseline lacks the group. `base` says what is known of
  the base side: `:known` (`base_total` is the group's total there), `:missing` (the base side lacks the
  group, or the rule) or `:unknown` (no base, or base rows without the group column, which are then
  compared on the rule's total); `base_total` is nil unless `base` is `:known`. A
  group's `status` is `:rose` when it rose against either side, `:new` when it has findings and the
  base side (or, without base rows, the committed baseline) lacks it, `:gone` when it has no
  findings left and that same side has it (a note says so; it is no violation), and `:pass` otherwise.
  Such a rule's `violation` is true when any group rose, and its `rose` lists only the rows of the
  groups that rose, each against the base branch's row when its group rose there.

  `allow_rise` is nil unless the rule sets `allow_rise:` (a hard ceiling rule). A rise against the base
  branch is then a `:review` instead of a `:fail`, with a note, when the rule's total is at most `to`, and
  for a rule with groups the groups' rises over their base totals together fit in `to` minus the base
  total (a call moved between groups is not a rise of the total); it says whether that happened in
  `applied`. A rise over the committed baseline is never allowed. With a base, a note also says how much
  room is left, whether or not anything rose.

  For a ledger rule, `new`, `changed` and `resolved` split the findings against the base side:
  `changed` lists the findings present on both sides whose `data` differs (they are also in `new`
  when the rule sets `count_changed: true`).
  """

  alias DebtCeiling.{Finding, Rule}

  @enforce_keys [:rule, :policy, :tier, :status]
  defstruct [
    :rule,
    :policy,
    :tier,
    :status,
    :total,
    :baseline_total,
    :base_total,
    :error,
    violation: false,
    rose: [],
    findings: [],
    new: [],
    changed: [],
    resolved: [],
    groups: [],
    allow_rise: nil,
    notes: [],
    group_notes: [],
    reasons: []
  ]

  @type reason ::
          :rise
          | :uncommitted_rise
          | :uncommitted_fall
          | :stale_baseline
          | :no_baseline
          | :overdue
          | :error
          | :violation

  @reasons [
    :rise,
    :uncommitted_rise,
    :uncommitted_fall,
    :stale_baseline,
    :no_baseline,
    :overdue,
    :error,
    :violation
  ]

  @typedoc """
  A hard rule's `allow_rise:`: `applied` is true when it is why a rise against the base branch did not
  fail, so only for a `:review` the allowance made, never for a rule that fails. `left` is how much the
  base branch's total leaves under `to` (nil without a base total).
  """
  @type allow_rise :: %{
          to: pos_integer(),
          reason: String.t(),
          applied: boolean(),
          left: non_neg_integer() | nil
        }

  @type group :: %{
          group: String.t(),
          total: non_neg_integer(),
          baseline_total: non_neg_integer() | nil,
          base_total: non_neg_integer() | nil,
          base: :known | :missing | :unknown,
          status: :pass | :rose | :new | :gone
        }

  @type t :: %__MODULE__{
          rule: atom(),
          policy: Rule.policy(),
          tier: Rule.tier(),
          status: :pass | :review | :fail,
          total: non_neg_integer() | nil,
          baseline_total: non_neg_integer() | nil,
          base_total: non_neg_integer() | nil,
          rose: [{[String.t()], non_neg_integer(), non_neg_integer()}],
          findings: [Finding.t()],
          new: [Finding.t()],
          changed: [Finding.t()],
          resolved: [Finding.t()],
          groups: [group()],
          allow_rise: allow_rise() | nil,
          notes: [String.t()],
          group_notes: [String.t()],
          error: String.t() | nil,
          violation: boolean(),
          reasons: [reason()]
        }

  @doc false
  # An allowance is applied only when it is why a rise did not fail, so a rule that fails for another
  # reason (an uncommitted fall, an error, a missed deadline) has not applied it, whatever the policy
  # found.
  @spec settle_allowance(t()) :: t()
  def settle_allowance(
        %__MODULE__{status: :fail, allow_rise: %{applied: true} = allow} = outcome
      ),
      do: %{outcome | allow_rise: %{allow | applied: false}}

  def settle_allowance(%__MODULE__{} = outcome), do: outcome

  @doc false
  # Adds `reason` to the outcome's `reasons`, once, in the order of the `t:reason/0` type.
  @spec add_reason(t(), reason()) :: t()
  def add_reason(%__MODULE__{reasons: reasons} = outcome, reason) when reason in @reasons do
    %{outcome | reasons: Enum.filter(@reasons, &(&1 == reason or &1 in reasons))}
  end
end
