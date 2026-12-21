defmodule DebtCeiling.Policy.Ledger do
  @moduledoc """
  The ledger policy: findings are compared with the base branch's by fingerprint, and new ones violate.

  A finding in head only is `new`; in base only, `resolved`. A finding present on both sides with
  different `data` is `changed`: it is counted in the notes and is neither new nor a violation unless the
  rule sets `count_changed: true`. With `scope: :changed` and a list of changed files, only findings whose
  `file` or `data[:files]` intersect that list are considered, on both sides. Without a base nothing can be
  compared, so every finding is reported and there is no violation.
  """

  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.{Finding, Outcome, Rule}

  @doc "Compares `head` with `base` (or reports `head` alone when `base` is `nil`)."
  @spec evaluate(Rule.t(), [Finding.t()], [Finding.t()] | nil, [String.t()] | nil) :: Outcome.t()
  def evaluate(%Rule{} = rule, head, base, changed_files) do
    head = head |> Finding.assign_fingerprints() |> scoped(rule, changed_files)

    outcome = %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: :pass,
      total: length(head),
      findings: head
    }

    case base do
      nil ->
        %{outcome | notes: ["no base to compare with"]}

      base ->
        compare(
          outcome,
          rule,
          head,
          scoped(Finding.assign_fingerprints(base), rule, changed_files)
        )
    end
  end

  defp compare(outcome, rule, head, base) do
    base_by_fp = Map.new(base, &{&1.fingerprint, &1})
    head_fps = MapSet.new(head, & &1.fingerprint)

    {added, present} = Enum.split_with(head, &(not is_map_key(base_by_fp, &1.fingerprint)))
    changed = Enum.filter(present, &(&1.data != base_by_fp[&1.fingerprint].data))
    resolved = Enum.reject(base, &MapSet.member?(head_fps, &1.fingerprint))
    new = if Keyword.get(rule.opts, :count_changed, false), do: added ++ changed, else: added

    %{
      outcome
      | status: Tier.status(rule.tier, new != []),
        new: new,
        resolved: resolved,
        notes: notes(new, changed)
    }
  end

  defp notes(new, changed) do
    Enum.reject(
      [
        if(new != [], do: "#{length(new)} new"),
        if(changed != [], do: "#{length(changed)} changed")
      ],
      &is_nil/1
    )
  end

  defp scoped(findings, %Rule{opts: opts}, changed_files) when is_list(changed_files) do
    if Keyword.get(opts, :scope) == :changed do
      changed = MapSet.new(changed_files)
      Enum.filter(findings, &touches?(&1, changed))
    else
      findings
    end
  end

  defp scoped(findings, _rule, nil), do: findings

  defp touches?(finding, changed) do
    files = [finding.file | List.wrap(Map.get(finding.data, :files))]
    Enum.any?(files, &MapSet.member?(changed, &1))
  end
end
