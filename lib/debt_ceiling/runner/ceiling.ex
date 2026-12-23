defmodule DebtCeiling.Runner.Ceiling do
  @moduledoc false
  # A ceiling rule's run: reads the committed baseline, judges the counts in the run's mode (see
  # `DebtCeiling.Runner`) and writes the baseline where the mode allows.

  alias DebtCeiling.{Baseline, Finding, Join, Outcome, Rule}
  alias DebtCeiling.Policy.Ceiling, as: CeilingPolicy
  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.Runner.Base
  alias DebtCeiling.Sources.DebtTags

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
        total -> {as_judged(rule, total), nil}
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

  # What a baseline is judged as. A debt tag's own row counts 0 whatever the file says: a file of alpha.1
  # has 1 there, and a total that is one too high would hide the first new call of the tag. The file
  # itself is compared as it is, so that a run writes it again, and `--check` calls it a fall.
  defp as_judged(%Rule{source: DebtTags}, %Baseline{} = baseline), do: Join.zero_tags(baseline)
  defp as_judged(_rule, baseline), do: baseline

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
    outcome = CeilingPolicy.evaluate(rule, findings, as_judged(rule, committed), base_total)
    counted = Baseline.from_findings(rule.name, findings)

    case committed do
      _ when outcome.violation or base_error != nil ->
        {outcome, nil}

      :missing ->
        # The run writes the file, so "no baseline yet" is no longer true when it is reported.
        write(drop_no_baseline_note(outcome), counted, nil, root)

      %Baseline{rows: rows} = old ->
        if rows != counted.rows,
          do: write(outcome, counted, Baseline.total(old), root),
          else: {outcome, nil}
    end
  end

  # The one place that decides a `--check` failure about the committed file, whatever the tier: an
  # uncommitted fall, or no committed baseline (which would let the next branch seed a higher one).
  defp check(rule, findings, committed, base_total) do
    outcome = CeilingPolicy.evaluate(rule, findings, as_judged(rule, committed), base_total)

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
        case committed_problems(rule, outcome, old) do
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
        |> check_failure(:no_baseline, no_baseline_message(rule.name))
    end
  end

  # A grouped rule's committed file is judged per group: a fall, or a counted group it lacks. Rows
  # too short for the group column are in no group, so they are a fall of their own (a local run
  # drops them).
  defp committed_problems(rule, outcome, old) do
    case Keyword.get(rule.opts, :group_by) do
      nil ->
        if Baseline.total(old) > outcome.total,
          do: [{:uncommitted_fall, fall_message(rule.name)}],
          else: []

      column ->
        short =
          if CeilingPolicy.short_rows?(old, column),
            do: [{:uncommitted_fall, fall_message(rule.name)}],
            else: []

        # A tag's own row of alpha.1 says 1: the file is to be written again.
        old_tags =
          if rule.source == DebtTags and Join.old_tag_rows?(old),
            do: [{:uncommitted_fall, fall_message(rule.name)}],
            else: []

        found =
          for f <- outcome.findings, f.key != [], into: MapSet.new(), do: Enum.at(f.key, column)

        short ++
          old_tags ++
          for g <- outcome.groups,
              problem = group_problem(rule.name, g, g.group in found),
              do: problem
    end
  end

  # `found?`: the group has findings, which may all count 0 (a tag nobody calls: a total of 0 that is
  # still a group).
  defp group_problem(name, %{baseline_total: nil} = g, true),
    do:
      {:no_baseline,
       "no committed baseline for #{g.group}: run mix debt_ceiling and commit #{path(name)}"}

  # A group the committed file has with nothing left in it, even at 0, is to be dropped.
  defp group_problem(name, %{baseline_total: before, total: total} = g, found?)
       when is_integer(before) and (before > total or not found?),
       do:
         {:uncommitted_fall,
          "uncommitted fall in #{g.group}: run mix debt_ceiling and commit #{path(name)}"}

  defp group_problem(_name, _group, _found?), do: nil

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

  defp fall_message(name),
    do: "uncommitted fall: run mix debt_ceiling and commit #{Baseline.relative_path(name)}"

  defp no_baseline_message(name),
    do: "no committed baseline: run mix debt_ceiling and commit #{Baseline.relative_path(name)}"
end
