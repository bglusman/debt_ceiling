defmodule DebtCeiling.Policy.Ceiling do
  @moduledoc false
  # The ceiling policy: the count of findings may fall but never rise.
  #
  # The count is checked against the committed baseline and, when a base total is known, against the base
  # branch, so raising the committed file to match a rise does not hide it.

  alias DebtCeiling.{Baseline, Finding, Outcome, Rule}
  alias DebtCeiling.Policy.Tier

  @typedoc """
  A rule's baseline: the count of each key (`[file]` by default, or a composite key's columns), as
  read from `.debt_ceiling/<rule>.txt`. The total is the sum of the rows.
  """
  @type baseline :: %DebtCeiling.Baseline{rule: atom(), rows: %{[String.t()] => pos_integer()}}

  @doc """
  Judges `findings` against the committed baseline and the base branch's baseline.

  `committed` is `:missing` when the working tree has no baseline file. `base` is the base branch's
  baseline (or its total as an integer), `:missing` when the base branch does not have the rule (a
  new rule), `:missing_baseline` when the base branch configures the rule but has no baseline for it,
  or `nil` when no base was consulted. A violation is `:fail` for a hard rule,
  `:review` for a reviewed rule and `:pass` with a note for an advisory rule.

  `rose` names the keys whose count exceeds the base branch's row when the total rose against the base
  branch (and its rows are known), and otherwise the keys whose count exceeds the committed row.
  """
  @spec evaluate(
          Rule.t(),
          [Finding.t()],
          baseline() | :missing,
          baseline() | non_neg_integer() | :missing | :missing_baseline | nil
        ) :: Outcome.t()
  def evaluate(%Rule{} = rule, findings, committed, base) do
    counted = Baseline.from_findings(rule.name, findings)
    total = Baseline.total(counted)

    {committed_total, committed_rose, committed_notes, committed_violation?} =
      judge_committed(committed, counted, total)

    {base_total, base_rose, base_notes, base_violation?} = judge_base(base, counted, total)

    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: Tier.status(rule.tier, committed_violation? or base_violation?),
      total: total,
      baseline_total: committed_total,
      base_total: base_total,
      rose: if(base_violation? and base_rose != nil, do: base_rose, else: committed_rose),
      violation: committed_violation? or base_violation?,
      findings: findings,
      notes: committed_notes ++ base_notes
    }
  end

  defp judge_committed(:missing, _counted, _total), do: {nil, [], ["no baseline yet"], false}

  defp judge_committed(%Baseline{} = committed, counted, total) do
    committed_total = Baseline.total(committed)
    rose = rose(committed, counted)

    if total > committed_total do
      {committed_total, rose,
       ["rose from #{committed_total} to #{total} against the committed baseline"], true}
    else
      {committed_total, rose, [], false}
    end
  end

  defp judge_base(nil, _counted, _total), do: {nil, nil, [], false}
  defp judge_base(:missing, _counted, total), do: {nil, nil, ["new rule: #{total}"], false}

  defp judge_base(:missing_baseline, _counted, total),
    do:
      {nil, nil, ["the base branch configures this rule but has no baseline for it: #{total}"],
       false}

  defp judge_base(%Baseline{} = base, counted, total),
    do: judge_base_total(Baseline.total(base), rose(base, counted), total)

  defp judge_base(base, _counted, total) when is_integer(base),
    do: judge_base_total(base, nil, total)

  defp judge_base_total(base, rose, total) when total > base,
    do: {base, rose, ["rose from #{base} to #{total} against the base branch"], true}

  defp judge_base_total(base, rose, _total), do: {base, rose, [], false}

  # `{key, before, counted}` for each key counted above its row in `before`, sorted.
  defp rose(%Baseline{rows: rows}, %Baseline{rows: counts}) do
    counts
    |> Enum.filter(fn {key, count} -> count > Map.get(rows, key, 0) end)
    |> Enum.map(fn {key, count} -> {key, Map.get(rows, key, 0), count} end)
    |> Enum.sort()
  end
end
