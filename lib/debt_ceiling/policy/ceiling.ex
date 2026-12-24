defmodule DebtCeiling.Policy.Ceiling do
  @moduledoc false
  # The ceiling policy: the count of findings may fall but never rise.
  #
  # The count is checked against the committed baseline and, when a base total is known, against the base
  # branch, so raising the committed file to match a rise does not hide it.
  #
  # With `group_by: column`, each value of that key column is a group with its own total, judged the
  # same way on both sides: a call moved from one group to another is a rise, a move within a group is
  # not.
  #
  # A hard rule with `allow_rise: [to: n, reason: r]` makes a rise against the base branch a `:review`
  # instead of a `:fail` when the rule's total is at most `n`. It excuses nothing else: not a rise over the
  # committed baseline (which `mix debt_ceiling.update` and a commit take care of), and not what other
  # parts of a run fail for.

  alias DebtCeiling.{Baseline, Finding, Outcome, Rule, Words}
  alias DebtCeiling.Policy.Tier

  @no_baseline_yet "no baseline yet"

  @doc false
  # The note of a rule with no committed baseline; a run that writes one or fails for it drops the note.
  @spec no_baseline_yet() :: String.t()
  def no_baseline_yet, do: @no_baseline_yet

  @typedoc """
  A rule's baseline: the count of each key (`[file]` by default, or a composite key's columns), as
  read from `.debt_ceiling/<rule>.txt`. The total is the sum of the rows.
  """
  @type baseline :: %DebtCeiling.Baseline{
          rule: atom(),
          rows: %{[String.t()] => non_neg_integer()}
        }

  @doc """
  Judges `findings` against the committed baseline and the base branch's baseline.

  `committed` is `:missing` when the working tree has no baseline file. `base` is the base branch's
  baseline (or its total as an integer), `:missing` when the base branch does not have the rule (a
  new rule), `:missing_baseline` when the base branch configures the rule but has no baseline for it,
  or `nil` when no base was consulted. A violation is `:fail` for a hard rule,
  `:review` for a reviewed rule and `:pass` with a note for an advisory rule.

  A hard rule's `allow_rise:` (see `allowance/1`) turns a rise against the base branch into a `:review` when
  the rule's total is at most its `to`, with a note; above it the rise fails, and the note says by how
  much. A base total already at `to` or more adds a note that the allowance can be deleted.

  `rose` names the keys whose count exceeds the base branch's row when the total rose against the base
  branch (and its rows are known), and otherwise the keys whose count exceeds the committed row.

  A rule with `group_by:` is judged per group (see `DebtCeiling.Outcome`): a group above its committed
  or base total is a violation, and one either side lacks is new, not a violation. A group that a side
  has only as rows with the count 0 (a debt tag nobody calls) has the ceiling 0 there: its first
  finding with a count is a rise. One that has no findings left is gone, even when its total was 0:
  listed with a note, and never a violation. A base given as a
  total is compared with the rule's total, its rows being unknown, and so is a base baseline with any
  row too short for the group column. Committed rows without the group column belong to no group.
  Call `check_keys/2` first: a finding key without the column is not counted in any group.
  """
  @spec evaluate(
          Rule.t(),
          [Finding.t()],
          baseline() | :missing,
          baseline() | non_neg_integer() | :missing | :missing_baseline | nil
        ) :: Outcome.t()
  def evaluate(%Rule{} = rule, findings, committed, base) do
    case Keyword.get(rule.opts, :group_by) do
      nil -> evaluate_total(rule, findings, committed, base)
      column -> evaluate_groups(rule, column, findings, committed, base)
    end
  end

  @doc """
  Checks that `group_by:`, when the rule sets it, is a column index every finding's key has.

  Returns `{:error, message}` naming the rule and the first key that is too short.
  """
  @spec check_keys(Rule.t(), [Finding.t()]) :: :ok | {:error, String.t()}
  def check_keys(%Rule{} = rule, findings) do
    case Keyword.get(rule.opts, :group_by) do
      nil ->
        :ok

      column when is_integer(column) and column >= 0 ->
        case Enum.find(findings, &(length(&1.key) <= column)) do
          nil ->
            :ok

          short ->
            {:error,
             "rule #{rule.name}: group_by: #{column} needs finding keys with at least " <>
               "#{column + 1} columns, got: #{inspect(short.key)}"}
        end

      other ->
        {:error,
         "rule #{rule.name}: group_by must be a non-negative integer (a key column index), " <>
           "got: #{inspect(other)}"}
    end
  end

  defp evaluate_total(rule, findings, committed, base) do
    counted = Baseline.from_findings(rule.name, findings)
    total = Baseline.total(counted)

    {committed_total, committed_rose, committed_notes, committed_violation?} =
      judge_committed(committed, counted, total)

    {base_total, base_rose, base_notes, base_violation?} = judge_base(base, counted, total)

    {status, allow_notes, allow_rise} =
      judge_allowance(rule, committed_violation?, base_violation?, base_total, total, nil)

    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: status,
      allow_rise: allow_rise,
      total: total,
      baseline_total: committed_total,
      base_total: base_total,
      rose: if(base_violation? and base_rose != nil, do: base_rose, else: committed_rose),
      violation: committed_violation? or base_violation?,
      reasons: if(committed_violation? or base_violation?, do: [:rise], else: []),
      findings: findings,
      notes: committed_notes ++ base_notes ++ allow_notes
    }
  end

  @doc false
  # The rule's `allow_rise:` as `%{to: n, reason: r}`; nil without one, and for a rule that is not hard
  # (the config refuses it there, as a rise of such a rule is never refused).
  @spec allowance(Rule.t()) :: %{to: pos_integer(), reason: String.t()} | nil
  def allowance(%Rule{tier: :hard, opts: opts}) do
    with allow when is_list(allow) <- Keyword.get(opts, :allow_rise),
         {:ok, to} <- Keyword.fetch(allow, :to),
         {:ok, reason} <- Keyword.fetch(allow, :reason) do
      %{to: to, reason: reason}
    else
      _ -> nil
    end
  end

  def allowance(%Rule{}), do: nil

  # The status, the notes and the report of the allowance. Only a rise of the total against the base
  # branch is let through, and only when nothing else is wrong with the rule: a rise over the committed
  # baseline fails as it always does. `allow_rise` says whether the allowance was used.
  #
  # `group_rises` is `{group, rise}` for each group of a grouped rule that rose over its base total (a
  # group the base lacks rises from 0), nil when the base's groups are not known. The groups' rises
  # together must fit in what the total may still rise: a call moved from one group to another is not a
  # rise of the total, and the allowance is for that.
  #
  # A run with a base also says how much room an allowance has left, whether or not anything rose: it
  # stays open to every pull request until the line is deleted.
  defp judge_allowance(
         rule,
         committed_violation?,
         base_violation?,
         base_total,
         total,
         group_rises
       ) do
    plain = Tier.status(rule.tier, committed_violation? or base_violation?)

    case allowance(rule) do
      nil ->
        {plain, [], nil}

      %{to: to, reason: reason} = allow ->
        stale = stale_allowance(base_total, to)
        rise? = base_violation? and not committed_violation?
        left = if is_integer(base_total), do: max(to - base_total, 0)

        # An allowance the base branch has used up allows nothing, whatever the total is now (a call moved
        # between groups can lower it).
        verdict =
          cond do
            not rise? -> :idle
            total > to -> :above
            stale != [] -> :stale
            group_rises == nil -> :used
            total <= base_total -> {:moved, group_rises}
            sum_rises(group_rises) > to - base_total -> {:groups_over, group_rises}
            true -> :used
          end

        {status, notes} =
          case verdict do
            :used ->
              {:review,
               [
                 "allow_rise: the total rose from #{base_total} to #{total} against the base branch, " <>
                   "which is allowed up to #{to}, leaving #{to - total}: #{reason}"
               ]}

            :above ->
              {plain,
               [
                 "allow_rise: the total is #{total - to} above the #{to} that allow_rise allows " <>
                   "(base #{base_total}, now #{total}): #{reason}"
               ]}

            {:moved, rises} ->
              {plain,
               [
                 "allow_rise: the total did not rise (base #{base_total}, now #{total}), so it does not " <>
                   "apply: it is for a rise of the total, not for a move between groups; " <>
                   "#{rises_text(rises)}: #{reason}"
               ]}

            {:groups_over, rises} ->
              {plain,
               [
                 "allow_rise: the groups rose by #{sum_rises(rises)} together over their base totals " <>
                   "(#{rises_text(rises, false)}), but the total may rise by #{to - base_total} at most " <>
                   "(base #{base_total}, allowed up to #{to}): #{reason}"
               ]}

            _ ->
              {plain, open_room(base_total, to, left, reason)}
          end

        {status, notes ++ stale, Map.merge(allow, %{applied: verdict == :used, left: left})}
    end
  end

  defp sum_rises(rises), do: rises |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  defp rises_text(rises, lead? \\ true) do
    text = Words.some(for({group, n} <- rises, do: "#{group} by #{n}"), 10)
    if lead?, do: "rose: #{text}", else: text
  end

  # What a run with a base says of an allowance that allows something, rise or no rise.
  defp open_room(base_total, to, left, reason) when is_integer(base_total) and base_total < to,
    do: [
      "allow_rise: room for #{left} more (base #{base_total}, up to #{to}), open to every pull " <>
        "request until the line is deleted: #{reason}"
    ]

  defp open_room(_base_total, _to, _left, _reason), do: []

  # An allowance the base branch has used up (or passed) allows nothing any more.
  defp stale_allowance(base_total, to) when is_integer(base_total) and base_total >= to,
    do: [
      "allow_rise: the base branch's total is already #{base_total}, so allow_rise to: #{to} " <>
        "allows nothing any more and can be deleted"
    ]

  defp stale_allowance(_base_total, _to), do: []

  defp judge_committed(:missing, _counted, _total), do: {nil, [], [@no_baseline_yet], false}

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
  defp rose(%Baseline{rows: rows}, %Baseline{rows: counts}), do: rose_rows(rows, counts)

  defp rose_rows(rows, counts) do
    counts
    |> Enum.filter(fn {key, count} -> count > Map.get(rows, key, 0) end)
    |> Enum.map(fn {key, count} -> {key, Map.get(rows, key, 0), count} end)
    |> Enum.sort()
  end

  defp evaluate_groups(rule, column, findings, committed, base) do
    counted = Baseline.from_findings(rule.name, findings)
    total = Baseline.total(counted)
    counted_groups = groups(counted, column)
    committed_groups = if committed == :missing, do: nil, else: groups(committed, column)

    # A base without rows (none consulted, a new rule, or a bare total) is judged on the rule's total,
    # and so is one with a row too short for the column (say, from before the rule was grouped): its
    # groups are unknown, and ignoring the short rows would let their debt return as a new group.
    {base_total, base_groups, rule_base_notes, rule_base_violation?} =
      case base do
        %Baseline{} ->
          if short_rows?(base, column) do
            {base_total, _rose, notes, violation?} =
              judge_base(Baseline.total(base), counted, total)

            {base_total, nil, notes, violation?}
          else
            {Baseline.total(base), groups(base, column), [], false}
          end

        other ->
          {base_total, _rose, notes, violation?} = judge_base(other, counted, total)

          {base_total, if(other in [:missing, :missing_baseline], do: :missing), notes,
           violation?}
      end

    judged =
      [counted_groups, committed_groups, base_groups]
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(&judge_group(&1, counted_groups, committed_groups, base_groups))

    committed_notes =
      for {g, _rose, true, _} <- judged,
          committed != :missing,
          do:
            "#{g.group} rose from #{g.baseline_total} to #{g.total} against the committed baseline"

    base_notes =
      for {g, _rose, _, base_rose?} <- judged,
          note =
            group_base_note(
              g,
              base_rose?,
              is_map(base_groups),
              is_map_key(counted_groups, g.group)
            ),
          do: note

    no_baseline = if committed == :missing, do: [@no_baseline_yet], else: []

    gone_notes = for {%{status: :gone} = g, _, _, _} <- judged, do: gone_note(g, rule.source)

    committed_violation? = Enum.any?(judged, fn {_, _, c?, _} -> c? end)
    base_violation? = rule_base_violation? or Enum.any?(judged, fn {_, _, _, b?} -> b? end)
    violation? = committed_violation? or base_violation?

    {status, allow_notes, allow_rise} =
      judge_allowance(
        rule,
        committed_violation?,
        base_violation?,
        base_total,
        total,
        group_rises(judged, base_groups)
      )

    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: status,
      allow_rise: allow_rise,
      total: total,
      baseline_total: if(committed == :missing, do: nil, else: Baseline.total(committed)),
      base_total: base_total,
      rose: judged |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort(),
      violation: violation?,
      reasons: if(violation?, do: [:rise], else: []),
      findings: findings,
      groups: Enum.map(judged, &elem(&1, 0)),
      notes:
        no_baseline ++
          committed_notes ++ rule_base_notes ++ base_notes ++ gone_notes ++ allow_notes,
      group_notes: committed_notes ++ base_notes
    }
  end

  # How much each group rose over its base total, a group the base lacks from 0; nil when the base's
  # groups are not known (then only the total can be compared).
  defp group_rises(judged, base_groups) when is_map(base_groups) do
    for {g, _rose, _committed_rose?, base_rose?} <- judged,
        rise = group_rise(g, base_rose?),
        rise > 0,
        do: {g.group, rise}
  end

  defp group_rises(_judged, _base_groups), do: nil

  defp group_rise(g, true), do: g.total - g.base_total
  defp group_rise(%{base: :missing} = g, false), do: g.total
  defp group_rise(_g, false), do: 0

  @doc false
  # Whether `baseline` has a row whose key is too short for the group column.
  @spec short_rows?(Baseline.t(), non_neg_integer()) :: boolean()
  def short_rows?(%Baseline{rows: rows}, column),
    do: Enum.any?(rows, fn {key, _count} -> length(key) <= column end)

  # `%{group => rows}` for the rows that have the group column.
  defp groups(%Baseline{rows: rows}, column) do
    rows
    |> Enum.filter(fn {key, _count} -> length(key) > column end)
    |> Enum.group_by(fn {key, _count} -> Enum.at(key, column) end)
    |> Map.new(fn {group, pairs} -> {group, Map.new(pairs)} end)
  end

  # `{group, rose, committed_rose?, base_rose?}`. `committed` is nil without a committed baseline;
  # `base` is nil without base rows and `:missing` for a rule the base side lacks.
  defp judge_group(name, counted, committed, base) do
    rows = Map.get(counted, name, %{})
    total = sum(rows)
    committed_rows = committed && Map.get(committed, name)
    base_rows = if is_map(base), do: Map.get(base, name, :missing), else: base
    baseline_total = committed_rows && sum(committed_rows)
    base_total = if is_map(base_rows), do: sum(base_rows), else: base_rows
    committed_rose? = is_integer(baseline_total) and total > baseline_total
    base_rose? = is_integer(base_total) and total > base_total

    # A group with findings of the count 0 only has a total of 0 and is still there: new when a side lacks
    # it, never gone.
    found? = rows != %{}

    status =
      cond do
        committed_rose? or base_rose? ->
          :rose

        found? and (base_total == :missing or (base_total == nil and baseline_total == nil)) ->
          :new

        not found? and had?(baseline_total, base_total) ->
          :gone

        true ->
          :pass
      end

    rose =
      cond do
        base_rose? -> rose_rows(base_rows, rows)
        committed_rose? -> rose_rows(committed_rows, rows)
        true -> []
      end

    {base_total, base} =
      case base_total do
        total when is_integer(total) -> {total, :known}
        :missing -> {nil, :missing}
        nil -> {nil, :unknown}
      end

    group = %{
      group: name,
      total: total,
      baseline_total: baseline_total,
      base_total: base_total,
      base: base,
      status: status
    }

    {group, rose, committed_rose?, base_rose?}
  end

  defp group_base_note(g, true, _base_rows?, _found?),
    do: "#{g.group} rose from #{g.base_total} to #{g.total} against the base branch"

  # A group the base rows lack; a rule the base side lacks has its own note.
  defp group_base_note(%{base: :missing} = g, false, true, true),
    do: "new #{g.group}: #{g.total}"

  defp group_base_note(_g, false, _base_rows?, _found?), do: nil

  # Whether the side a group is compared with has it, at any total: the base's groups, or the committed
  # baseline when there are none.
  defp had?(baseline_total, nil), do: baseline_total != nil
  defp had?(_baseline_total, :missing), do: false
  defp had?(_baseline_total, base_total) when is_integer(base_total), do: true

  # A group that vanished may be debt paid off or debt that is no longer looked for. A debt tag's own row
  # keeps its group as long as the tag is there, at 0 when nobody calls it, so for that source it is the
  # latter, unless the tag is in a dependency's code: that one has a row only while it is called.
  defp gone_note(%{group: name} = g, source) do
    side =
      if g.base == :known, do: "base #{g.base_total}", else: "baseline #{g.baseline_total}"

    why =
      if source == DebtCeiling.Sources.DebtTags,
        do:
          "its tag was removed or renamed, or is not compiled in this environment (or is a " <>
            "dependency's, no longer called)",
        else: "nothing is counted in it any more"

    "gone #{name} (#{side}): #{why}"
  end

  defp sum(rows), do: rows |> Map.values() |> Enum.sum()
end
