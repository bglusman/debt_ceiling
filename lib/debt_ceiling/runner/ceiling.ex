defmodule DebtCeiling.Runner.Ceiling do
  @moduledoc false
  # A ceiling rule's run: reads the committed baseline, judges the counts in the run's mode (see
  # `DebtCeiling.Runner`) and writes the baseline where the mode allows.

  alias DebtCeiling.{Baseline, Finding, Outcome, Rule, Words}
  alias DebtCeiling.Policy.Ceiling, as: CeilingPolicy
  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.Runner.Base

  @doc false
  # Judges a ceiling rule in `mode` and writes its baseline where the mode allows. `findings` is the
  # source's result and `base_total` the rule's `t:DebtCeiling.Runner.Base.total/0` (nil without a base).
  # Returns the outcome and the `{rule, old_total, new_total}` written, or nil.
  @spec run(
          Rule.t(),
          :local | :check | :update,
          String.t(),
          {:ok, [Finding.t()]} | {:error, String.t()},
          Base.total() | nil
        ) :: {Outcome.t(), {atom(), non_neg_integer() | nil, non_neg_integer()} | nil}
  def run(%Rule{policy: :ceiling} = rule, mode, root, findings, base_total) do
    committed = Baseline.read(root, rule.name)
    findings = check_keys(rule, findings)

    {base_total, base_error} =
      case base_total do
        {:error, message} -> {nil, message}
        total -> {total, nil}
      end

    {outcome, written} =
      case {mode, committed, findings} do
        # A broken baseline fails whatever the tier; under update it is replaced only when the
        # source succeeds, so a failing source leaves it broken.
        {:update, {:error, _} = broken, {:error, message}} ->
          {%{failure(rule, :fail, message) | notes: [committed_problem(rule, broken)]}, nil}

        {mode, {:error, _} = broken, findings} when mode != :update ->
          {%{failure(rule, :fail, committed_problem(rule, broken)) | notes: also(findings)}, nil}

        # Under --check no committed baseline fails whatever the tier; the source error is kept.
        {:check, :missing, {:error, message}} ->
          {%{
             Outcome.add_reason(failure(rule, :fail, message), :no_baseline)
             | notes: [no_baseline_message(rule.name)]
           }, nil}

        {_mode, _committed, {:error, message}} ->
          {failure(rule, Tier.error_status(rule.tier), message), nil}

        {:update, committed, {:ok, findings}} ->
          update(rule, findings, committed, base_total, root)

        {:local, committed, {:ok, findings}} ->
          local(rule, findings, unwrap(committed), base_total, base_error, root)

        {:check, committed, {:ok, findings}} ->
          {check(rule, findings, unwrap(committed), base_total), nil}
      end

    {base_failed(outcome, rule, base_error), written}
  end

  # A finding key without the `group_by:` column fails the rule like a failing source.
  defp check_keys(rule, {:ok, findings}) do
    with :ok <- CeilingPolicy.check_keys(rule, findings), do: {:ok, findings}
  end

  defp check_keys(_rule, {:error, _message} = error), do: error

  # A base baseline git could not read is treated like a failing source: signalled by `error` and status,
  # not by `violation`.
  defp base_failed(outcome, _rule, nil), do: outcome

  defp base_failed(%Outcome{} = outcome, rule, message) do
    status = Tier.worst(outcome.status, Tier.error_status(rule.tier))

    if outcome.error,
      do: %{outcome | status: status, notes: outcome.notes ++ [message]},
      else: Outcome.add_reason(%{outcome | status: status, error: message}, :error)
  end

  defp committed_problem(rule, {:error, :conflict}), do: conflict_message(rule.name)
  defp committed_problem(_rule, {:error, message}), do: message

  defp also({:error, message}), do: ["the source also failed: #{message}"]
  defp also({:ok, _findings}), do: []

  # Never raises a total: nothing is written for a violation (a rise against the committed baseline
  # or, with a base, against the base side) or an error (a base baseline git cannot read, like a
  # failing source, which never reaches here), so a missing file is not seeded above a base total.
  defp local(rule, findings, committed, base_total, base_error, root) do
    outcome = CeilingPolicy.evaluate(rule, findings, committed, base_total)
    counted = Baseline.from_findings(rule.name, findings)

    case committed do
      _ when outcome.violation or base_error != nil ->
        {with_rise_notes(rule, outcome, committed, counted), nil}

      :missing ->
        # The run writes the file, so "no baseline yet" is no longer true when it is reported.
        write(drop_no_baseline_note(outcome), counted, nil, root)

      %Baseline{rows: rows} = old ->
        if rows != counted.rows,
          do: write(outcome, counted, Baseline.total(old), root),
          else: {outcome, nil}
    end
  end

  # A reviewed rule's rise over the committed file is not written by a local run, and says what to do.
  defp with_rise_notes(rule, outcome, %Baseline{} = old, counted) do
    case rise_problems(rule, outcome, old, counted) do
      [] -> outcome
      problems -> %{outcome | notes: outcome.notes ++ Enum.map(problems, &elem(&1, 1))}
    end
  end

  defp with_rise_notes(_rule, outcome, _committed, _counted), do: outcome

  # The one place that decides a `--check` failure about the committed file, whatever the tier: an
  # uncommitted fall, an uncommitted rise of a reviewed rule, rows that differ from the counts at the
  # same total, or no committed baseline (which would let the next branch seed a higher one).
  defp check(rule, findings, committed, base_total) do
    outcome = CeilingPolicy.evaluate(rule, findings, committed, base_total)

    # Counts a local run could not write fail here too, so they cannot pass CI and then break every
    # later local run.
    case {Baseline.validate(Baseline.from_findings(rule.name, findings)), committed} do
      {{:error, message}, _committed} ->
        Outcome.add_reason(%{outcome | status: :fail, error: message}, :error)

      {:ok, committed} ->
        check_committed(rule, outcome, committed)
    end
  end

  defp check_committed(rule, outcome, committed) do
    case committed do
      %Baseline{} = old ->
        counted = Baseline.from_findings(rule.name, outcome.findings)

        case committed_problems(rule, outcome, old, counted) do
          [] ->
            outcome

          problems ->
            Enum.reduce(problems, %{outcome | status: :fail}, fn {reason, note}, outcome ->
              outcome |> Outcome.add_reason(reason) |> Map.update!(:notes, &(&1 ++ [note]))
            end)
        end

      :missing ->
        # "no baseline yet" is the local-mode note; here the failure note says it.
        outcome
        |> Map.update!(:notes, &List.delete(&1, CeilingPolicy.no_baseline_yet()))
        |> check_failure(:no_baseline, no_baseline_message(rule.name, fix(outcome)))
    end
  end

  # The problems of the committed file against the counts: `{reason, note}`. A fall, or rows that differ
  # at the same total (a rise in one file offset by a fall in another is allowed, but the file is to say
  # so). A rise over the committed file is the debt policy's to judge, so a hard rule fails for it as it
  # is, and an advisory rule does not; a reviewed rule's is a problem here (see `rise_problems/4`), as it
  # would otherwise pass with a file that is not the count.
  defp committed_problems(rule, outcome, old, counted) do
    problems =
      fall_problems(rule, outcome, old, counted) ++ rise_problems(rule, outcome, old, counted)

    if problems == [] and not rose?(outcome) and old.rows != counted.rows,
      do: [{:stale_baseline, stale_message(rule.name, old, counted, fix(outcome))}],
      else: problems
  end

  # A grouped rule's committed file is judged per group: a fall, or a counted group it lacks. Rows
  # too short for the group column are in no group, so they are a fall of their own (a local run
  # drops them).
  defp fall_problems(rule, outcome, old, counted) do
    case Keyword.get(rule.opts, :group_by) do
      nil ->
        if Baseline.total(old) > outcome.total,
          do: [{:uncommitted_fall, fall_message(rule.name, old, counted, fix(outcome))}],
          else: []

      column ->
        # Only the short rows are this note's: the groups say what happened in them.
        short =
          if CeilingPolicy.short_rows?(old, column),
            do: [
              {:uncommitted_fall,
               fall_message(rule.name, old, counted, fix(outcome), &(length(&1) <= column))}
            ],
            else: []

        found =
          for f <- outcome.findings, f.key != [], into: MapSet.new(), do: Enum.at(f.key, column)

        short ++
          for g <- outcome.groups,
              problem =
                group_problem(rule.name, g, g.group in found, column, {old, counted}, outcome),
              do: problem
    end
  end

  # What a reviewed rule's rise over the committed file asks for: the counts written and committed.
  defp rise_problems(%Rule{tier: :reviewed} = rule, outcome, old, counted) do
    case Keyword.get(rule.opts, :group_by) do
      nil ->
        if rose?(outcome),
          do: [{:uncommitted_rise, rise_message(rule.name, old, counted)}],
          else: []

      column ->
        for %{baseline_total: before, total: total} = g <- outcome.groups,
            is_integer(before) and total > before,
            do: {:uncommitted_rise, rise_message(rule.name, old, counted, g.group, column)}
    end
  end

  defp rise_problems(_rule, _outcome, _old, _counted), do: []

  # Whether the counts are above the committed file's, in the total or in a group.
  defp rose?(%Outcome{groups: [], baseline_total: before, total: total}),
    do: is_integer(before) and total > before

  defp rose?(%Outcome{groups: groups}),
    do: Enum.any?(groups, &(is_integer(&1.baseline_total) and &1.total > &1.baseline_total))

  # `found?`: the group has findings, which may all count 0 (a tag nobody calls: a total of 0 that is
  # still a group).
  defp group_problem(name, %{baseline_total: nil} = g, true, _column, _files, outcome),
    do:
      {:no_baseline,
       "no committed baseline for #{g.group}: #{run_and_commit(name, fix(outcome))}"}

  # A group the committed file has with nothing left in it, even at 0, is to be dropped.
  defp group_problem(
         name,
         %{baseline_total: before, total: total} = g,
         found?,
         column,
         {old, counted},
         outcome
       )
       when is_integer(before) and (before > total or not found?),
       do:
         {:uncommitted_fall,
          "uncommitted fall in #{g.group}: #{run_and_commit(name, fix(outcome))}" <>
            changed(old, counted, &(Enum.at(&1, column) == g.group), :fell)}

  defp group_problem(_name, _group, _found?, _column, _files, _outcome), do: nil

  defp path(name), do: Baseline.relative_path(name)

  defp check_failure(outcome, reason, note),
    do: Outcome.add_reason(%{outcome | status: :fail, notes: outcome.notes ++ [note]}, reason)

  # The counts become the committed baseline, so only the base side can still see a rise.
  defp update(rule, findings, committed, base_total, root) do
    counted = Baseline.from_findings(rule.name, findings)
    outcome = CeilingPolicy.evaluate(rule, findings, counted, base_total)

    case committed do
      {:ok, %Baseline{rows: rows}} when rows == counted.rows -> {outcome, nil}
      {:ok, old} -> write(outcome, counted, Baseline.total(old), root)
      _missing_or_unreadable -> write(outcome, counted, nil, root)
    end
  end

  defp unwrap({:ok, %Baseline{} = baseline}), do: baseline
  defp unwrap(:missing), do: :missing

  defp drop_no_baseline_note(%Outcome{} = outcome),
    do: %{outcome | notes: List.delete(outcome.notes, CeilingPolicy.no_baseline_yet())}

  defp write(%Outcome{} = outcome, %Baseline{} = counted, old_total, root) do
    case Baseline.write(root, counted) do
      :ok ->
        {outcome, {counted.rule, old_total, Baseline.total(counted)}}

      {:error, message} ->
        {Outcome.add_reason(%{outcome | status: :fail, error: message}, :error), nil}
    end
  end

  defp failure(rule, status, error) do
    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: status,
      error: error,
      reasons: [:error]
    }
  end

  defp conflict_message(name),
    do: "#{Baseline.relative_path(name)} has merge conflict markers; run mix debt_ceiling.update"

  # What fixes the committed file. A local run writes nothing for a rule that rose (against the committed
  # file or the base), so the advice there is the update, which does.
  defp fix(%Outcome{violation: true}), do: "mix debt_ceiling.update"
  defp fix(%Outcome{}), do: "mix debt_ceiling"

  defp run_and_commit(name, command), do: "run #{command} and commit #{path(name)}"

  defp fall_message(name, old, counted, command, only \\ fn _key -> true end),
    do: "uncommitted fall: #{run_and_commit(name, command)}" <> changed(old, counted, only, :fell)

  defp rise_message(name, old, counted, group \\ nil, column \\ nil) do
    {what, only} =
      if group,
        do: {" in #{group}", &(Enum.at(&1, column) == group)},
        else: {"", fn _key -> true end}

    "uncommitted rise#{what}: run mix debt_ceiling.update and commit #{path(name)}" <>
      changed(old, counted, only, :rose)
  end

  defp stale_message(name, old, counted, command),
    do:
      "the committed file differs from the counts at the same total: " <>
        run_and_commit(name, command) <> changed(old, counted, fn _key -> true end, :changed)

  @shown_rows 10

  # The rows that differ, ` (fell: lib/a.ex: 3 -> 2, ...)`, ten at most. A note about a fall lists the rows
  # that fell, one about a rise those that rose, and one about a file that is not the count (`:changed`)
  # all of them.
  defp changed(old, counted, only, kind) do
    rows =
      for key <- Enum.uniq(Map.keys(old.rows) ++ Map.keys(counted.rows)),
          only.(key),
          before = Map.get(old.rows, key, 0),
          now = Map.get(counted.rows, key, 0),
          kind == :changed or (kind == :fell and now < before) or (kind == :rose and now > before),
          do: {key, before, now}

    case Enum.sort(rows) do
      [] ->
        ""

      rows ->
        shown = Enum.map(rows, fn {key, b, n} -> "#{Enum.join(key, " ")}: #{b} -> #{n}" end)
        " (#{kind}: #{Words.some(shown, @shown_rows)})"
    end
  end

  defp no_baseline_message(name, command \\ "mix debt_ceiling"),
    do: "no committed baseline: #{run_and_commit(name, command)}"
end
