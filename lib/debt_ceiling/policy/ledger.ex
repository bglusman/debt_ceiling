defmodule DebtCeiling.Policy.Ledger do
  @moduledoc false
  # The ledger policy: findings are compared with the base branch's by fingerprint, and new ones violate.
  #
  # A finding in head only is `new`; in base only, `resolved`. A finding present on both sides with
  # different `data` is `changed`: it is listed in `changed` and counted in the notes, and is neither
  # new nor a violation unless the rule sets `count_changed: true`, when it is also new and the note
  # reads `"N new (including M changed)"`. With
  # `scope: :changed` and a list of changed files, only findings whose `file` or `data[:files]` intersect
  # that list are considered, on both sides. Without a base nothing can be
  # compared, so every finding is reported and there is no violation.
  #
  # Findings that share a fingerprint all stay in `findings` and `total`, but the new/changed/resolved split
  # sees each fingerprint once (the first head finding with it, or the first base finding for resolved).

  alias DebtCeiling.{Finding, Outcome, Rule}
  alias DebtCeiling.Policy.Tier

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
        %{outcome | notes: ["no base to compare with: run with --base REF"]}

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

    {added, present} =
      head
      |> Enum.uniq_by(& &1.fingerprint)
      |> Enum.split_with(&(not is_map_key(base_by_fp, &1.fingerprint)))

    changed = Enum.filter(present, &(&1.data != base_by_fp[&1.fingerprint].data))

    resolved =
      base
      |> Enum.reject(&MapSet.member?(head_fps, &1.fingerprint))
      |> Enum.uniq_by(& &1.fingerprint)

    count_changed? = Keyword.get(rule.opts, :count_changed, false)
    new = if count_changed?, do: added ++ changed, else: added

    %{
      outcome
      | status: Tier.status(rule.tier, new != []),
        violation: new != [],
        reasons: if(new != [], do: [:violation], else: []),
        new: new,
        changed: changed,
        resolved: resolved,
        notes: notes(added, changed, count_changed?)
    }
  end

  defp notes(added, changed, true) do
    case {length(added) + length(changed), length(changed)} do
      {0, _} -> []
      {n, 0} -> ["#{n} new"]
      {n, m} -> ["#{n} new (including #{m} changed)"]
    end
  end

  defp notes(added, changed, false) do
    [{added, "new"}, {changed, "changed"}]
    |> Enum.reject(fn {list, _} -> list == [] end)
    |> Enum.map(fn {list, word} -> "#{length(list)} #{word}" end)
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
