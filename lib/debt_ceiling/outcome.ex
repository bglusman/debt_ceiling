defmodule DebtCeiling.Outcome do
  @moduledoc """
  The result of running one rule: a status, the counts behind it and any notes.

  `violation` is true when the policy found a violation, whatever status the tier makes of it (an advisory
  rule's violation is still a `:pass`). `:fail` is the only status that makes the run exit non-zero. `rose` lists `{key, committed, counted}`
  for each key whose count exceeds its committed row.
  """

  alias DebtCeiling.Finding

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
    resolved: [],
    notes: []
  ]

  @type t :: %__MODULE__{
          rule: atom(),
          policy: atom(),
          tier: atom(),
          status: :pass | :review | :fail,
          total: non_neg_integer() | nil,
          baseline_total: non_neg_integer() | nil,
          base_total: non_neg_integer() | nil,
          rose: [{[String.t()], non_neg_integer(), non_neg_integer()}],
          findings: [Finding.t()],
          new: [Finding.t()],
          resolved: [Finding.t()],
          notes: [String.t()],
          error: String.t() | nil,
          violation: boolean()
        }
end
