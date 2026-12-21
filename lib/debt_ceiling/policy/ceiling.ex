defmodule DebtCeiling.Policy.Ceiling do
  @moduledoc """
  The ceiling policy: the count of findings may fall but never rise.

  The count is checked against the committed baseline and, when a base total is known, against the base
  branch, so raising the committed file to match a rise does not hide it.
  """

  alias DebtCeiling.{Baseline, Finding, Outcome, Rule}

  @doc """
  Judges `findings` against the committed baseline and the base branch's total.

  `committed` is `:missing` when the working tree has no baseline file. `base_total` is an integer, `:missing`
  when the base branch has no baseline for the rule (a new rule), or `nil` when no base was consulted.
  A violation is `:fail` for a hard rule, `:review` for a reviewed rule and `:pass` with a note for an
  advisory rule.
  """
  @spec evaluate(
          Rule.t(),
          [Finding.t()],
          Baseline.t() | :missing,
          non_neg_integer() | :missing | nil
        ) :: Outcome.t()
  def evaluate(%Rule{} = rule, findings, committed, base_total) do
    counted = Baseline.from_findings(rule.name, findings)
    total = Baseline.total(counted)

    {committed_total, rose, committed_notes, committed_violation?} =
      judge_committed(committed, counted, total)

    {base, base_notes, base_violation?} = judge_base(base_total, total)

    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: status(rule.tier, committed_violation? or base_violation?),
      total: total,
      baseline_total: committed_total,
      base_total: base,
      rose: rose,
      findings: findings,
      notes: committed_notes ++ base_notes
    }
  end

  defp judge_committed(:missing, _counted, _total), do: {nil, [], ["no baseline yet"], false}

  defp judge_committed(%Baseline{rows: rows} = committed, %Baseline{rows: counts}, total) do
    committed_total = Baseline.total(committed)

    rose =
      counts
      |> Enum.filter(fn {key, count} -> count > Map.get(rows, key, 0) end)
      |> Enum.map(fn {key, count} -> {key, Map.get(rows, key, 0), count} end)
      |> Enum.sort()

    if total > committed_total do
      {committed_total, rose,
       ["rose from #{committed_total} to #{total} against the committed baseline"], true}
    else
      {committed_total, rose, [], false}
    end
  end

  defp judge_base(nil, _total), do: {nil, [], false}
  defp judge_base(:missing, total), do: {nil, ["new rule: #{total}"], false}

  defp judge_base(base, total) when is_integer(base) and total > base,
    do: {base, ["rose from #{base} to #{total} against the base branch"], true}

  defp judge_base(base, _total) when is_integer(base), do: {base, [], false}

  defp status(_tier, false), do: :pass
  defp status(:hard, true), do: :fail
  defp status(:reviewed, true), do: :review
  defp status(:advisory, true), do: :pass
end
