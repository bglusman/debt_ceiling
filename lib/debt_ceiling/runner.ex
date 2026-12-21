defmodule DebtCeiling.Runner do
  @moduledoc """
  Runs the configured rules and returns a `DebtCeiling.Report`. It prints nothing.

  Modes (spec 6.1):

    * `:local` - writes a ceiling rule's baseline when its rows differ from the counts and the counted
      total is not above the committed one (a missing file is written). Never raises a total.
    * `:check` - writes nothing. A committed total above the counted total is an uncommitted fall: the
      rule fails with a note. Stale rows with an equal total pass.
    * `:update` - writes every ceiling rule's counts, rises included, replacing a file with merge
      conflict markers or one that does not parse. The written baseline is what the rule is judged
      against, so only the base side can report the rise.

  In `:local` and `:check` modes a baseline with merge conflict markers, or one that does not parse,
  fails its rule whatever the tier. A source that fails is a violation at the rule's tier, with its
  message in the outcome's `error`; it is never counted as zero findings, and no baseline is written for
  it.

  With `base:`, ceiling rules are also judged against the base side's committed totals (read from the
  base side's baseline files whatever state its config is in), and the report lists new, removed and
  changed rules. A base baseline git cannot read is a violation at the rule's tier, like a failing
  source.

  Options: `mode:` (default `:local`), `base:` (a git ref), `rules:` (names to run; writes apply only to
  them) and `today:` (default `Date.utc_today/0`).
  """

  alias DebtCeiling.{Baseline, Config, Context, Files, Finding, Outcome, Report, Rule}
  alias DebtCeiling.Policy.{Ceiling, Ledger, Signal, Tier}
  alias DebtCeiling.Runner.Base

  @modes [:local, :check, :update]
  @option_keys [:mode, :base, :rules, :today]
  @no_config "No .debt_ceiling.exs found. Run mix igniter.install debt_ceiling, or create one (see the README)."

  @type opts :: [
          mode: :local | :check | :update,
          base: String.t() | nil,
          rules: [atom()] | nil,
          today: Date.t()
        ]

  @spec run(String.t(), opts()) :: {:ok, Report.t()} | {:error, String.t()}
  def run(root, opts \\ []) do
    root = Path.expand(root)

    with :ok <- validate_opts(opts),
         {:ok, config} <- load_config(root),
         {:ok, rules} <- select_rules(config, opts[:rules]),
         {:ok, base} <- Base.prepare(root, opts[:base]) do
      {base_totals, total_notes} = Base.ceiling_totals(base, root, rules)

      run = %{
        root: root,
        config: config,
        mode: Keyword.get(opts, :mode, :local),
        base: base,
        base_totals: base_totals,
        today: opts[:today] || Date.utc_today()
      }

      {outcomes, written} =
        rules
        |> Enum.map(&run_rule(&1, run))
        |> Enum.unzip()

      {:ok,
       %Report{
         root: root,
         mode: run.mode,
         base: Base.info(base),
         outcomes: outcomes,
         lifecycle: Base.lifecycle(base, config, rules, base_totals),
         written: Enum.reject(written, &is_nil/1),
         notes: if(base, do: base.notes, else: []) ++ total_notes,
         today: run.today
       }}
    end
  end

  defp validate_opts(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, "options must be a keyword list, got: #{inspect(opts)}"}

      (unknown = Keyword.keys(opts) -- @option_keys) != [] ->
        {:error,
         "unknown option #{Enum.map_join(unknown, ", ", &inspect/1)}; known options: " <>
           Enum.map_join(@option_keys, ", ", &inspect/1)}

      Keyword.get(opts, :mode, :local) not in @modes ->
        {:error,
         "mode must be one of #{inspect(@modes)}, got: #{inspect(Keyword.get(opts, :mode))}"}

      not (is_nil(opts[:base]) or is_binary(opts[:base])) ->
        {:error, "base must be a git ref string, got: #{inspect(opts[:base])}"}

      not (is_nil(opts[:rules]) or (is_list(opts[:rules]) and Enum.all?(opts[:rules], &is_atom/1))) ->
        {:error, "rules must be a list of rule names, got: #{inspect(opts[:rules])}"}

      not (is_nil(opts[:today]) or is_struct(opts[:today], Date)) ->
        {:error, "today must be a Date, got: #{inspect(opts[:today])}"}

      true ->
        :ok
    end
  end

  defp load_config(root) do
    case Config.load(root) do
      {:ok, config} -> {:ok, config}
      {:error, :not_found} -> {:error, @no_config}
      {:error, message} -> {:error, message}
    end
  end

  defp select_rules(config, nil), do: {:ok, config.rules}
  defp select_rules(_config, []), do: {:error, "rules: [] selects no rules"}

  defp select_rules(config, names) do
    known = Enum.map(config.rules, & &1.name)

    case Enum.uniq(names) -- known do
      [] ->
        {:ok, Enum.filter(config.rules, &(&1.name in names))}

      unknown ->
        {:error,
         "unknown rule #{Enum.map_join(unknown, ", ", &inspect/1)}; configured rules: " <>
           if(known == [], do: "(none)", else: Enum.map_join(known, ", ", &inspect/1))}
    end
  end

  # Returns the rule's outcome and the `{rule, old, new}` it wrote, or nil.
  defp run_rule(%Rule{policy: :ceiling} = rule, run) do
    committed = read_committed(run.root, rule.name)

    {base_total, base_error} =
      case Map.get(run.base_totals, rule.name) do
        {:error, message} -> {nil, message}
        total -> {total, nil}
      end

    {outcome, written} =
      case {run.mode, committed, findings(rule, run)} do
        # A broken baseline fails whatever the tier; under update it is replaced only when the
        # source succeeds, so a failing source leaves it broken.
        {:update, {:error, _} = broken, {:error, message}} ->
          {%{base_outcome(rule, :fail, message) | notes: [committed_problem(rule, broken)]}, nil}

        {mode, {:error, _} = broken, findings} when mode != :update ->
          {%{base_outcome(rule, :fail, committed_problem(rule, broken)) | notes: also(findings)},
           nil}

        {_mode, _committed, {:error, message}} ->
          {source_failed(rule, message), nil}

        {:update, committed, {:ok, findings}} ->
          update(rule, findings, committed, base_total, run.root)

        {:local, committed, {:ok, findings}} ->
          local(rule, findings, unwrap(committed), base_total, run.root)

        {:check, committed, {:ok, findings}} ->
          {check(rule, findings, unwrap(committed), base_total), nil}
      end

    {base_failed(outcome, rule, base_error), written}
  end

  defp run_rule(%Rule{policy: :ledger} = rule, run) do
    case findings(rule, run) do
      {:ok, head} ->
        {base_findings, changed_files} = ledger_base(rule, run)
        {Ledger.evaluate(rule, head, base_findings, changed_files), nil}

      {:error, message} ->
        {source_failed(rule, message), nil}
    end
  end

  defp run_rule(%Rule{policy: :signal} = rule, run) do
    case findings(rule, run) do
      {:ok, findings} -> {Signal.evaluate(rule, findings), nil}
      {:error, message} -> {source_failed(rule, message), nil}
    end
  end

  # A base baseline git could not read is treated like a failing source: a violation at the tier.
  defp base_failed(outcome, _rule, nil), do: outcome

  defp base_failed(%Outcome{} = outcome, rule, message) do
    status = worst(outcome.status, Tier.status(rule.tier, true))

    if outcome.error,
      do: %{outcome | status: status, notes: outcome.notes ++ [message]},
      else: %{outcome | status: status, error: message}
  end

  defp worst(a, b) do
    rank = %{pass: 0, review: 1, fail: 2}
    if rank[a] >= rank[b], do: a, else: b
  end

  defp committed_problem(rule, {:error, :conflict}), do: conflict_message(rule.name)
  defp committed_problem(_rule, {:error, message}), do: message

  defp also({:error, message}), do: ["the source also failed: #{message}"]
  defp also({:ok, _findings}), do: []

  # The base side of a ledger rule: `{base_findings, changed_files}`. Without base findings there is
  # nothing to compare, so the ledger reports HEAD alone (Task 12 computes them from a base worktree).
  defp ledger_base(_rule, _run), do: {nil, nil}

  defp local(rule, findings, committed, base_total, root) do
    outcome = Ceiling.evaluate(rule, findings, committed, base_total)
    counted = Baseline.from_findings(rule.name, findings)

    case committed do
      :missing ->
        write(outcome, counted, nil, root)

      %Baseline{rows: rows} = old ->
        old_total = Baseline.total(old)

        if rows != counted.rows and outcome.total <= old_total,
          do: write(outcome, counted, old_total, root),
          else: {outcome, nil}
    end
  end

  defp check(rule, findings, committed, base_total) do
    outcome = Ceiling.evaluate(rule, findings, committed, base_total)

    case committed do
      %Baseline{} = old ->
        if Baseline.total(old) > outcome.total,
          do: %{outcome | status: :fail, notes: outcome.notes ++ [fall_message(rule.name)]},
          else: outcome

      :missing ->
        outcome
    end
  end

  # The counts become the committed baseline, so only the base side can still see a rise.
  defp update(rule, findings, committed, base_total, root) do
    counted = Baseline.from_findings(rule.name, findings)
    outcome = Ceiling.evaluate(rule, findings, counted, base_total)

    case committed do
      {:ok, %Baseline{rows: rows}} when rows == counted.rows -> {outcome, nil}
      {:ok, old} -> write(outcome, counted, Baseline.total(old), root)
      _missing_or_unreadable -> write(outcome, counted, nil, root)
    end
  end

  defp unwrap({:ok, %Baseline{} = baseline}), do: baseline
  defp unwrap(:missing), do: :missing

  defp write(%Outcome{} = outcome, %Baseline{} = counted, old_total, root) do
    case Baseline.write(root, counted) do
      :ok ->
        {outcome, {counted.rule, old_total, Baseline.total(counted)}}

      {:error, message} ->
        message = String.replace(message, Path.join(root, ".debt_ceiling"), ".debt_ceiling")
        {%{outcome | status: :fail, error: message}, nil}
    end
  end

  # Read with paths relative to the root, for messages in the report.
  defp read_committed(root, name) do
    rel = rel_path(name)

    case File.read(Path.join(root, rel)) do
      {:ok, text} ->
        case Baseline.parse(text, name) do
          {:error, message} when is_binary(message) -> {:error, "#{rel}: #{message}"}
          other -> other
        end

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:error, "cannot read #{rel}: #{:file.format_error(reason)}"}
    end
  end

  defp findings(rule, run) do
    context = %Context{
      root: run.root,
      config: run.config,
      rule: rule,
      files: Files.for_rule(run.config, rule),
      changed_files: run.base && run.base.changed_files,
      cache_dir: Path.join(run.root, "_build/debt_ceiling/cache"),
      today: run.today
    }

    call_source(rule.source, context, rule.opts)
  end

  defp call_source(source, context, opts) do
    source.findings(context, opts) |> check_findings(source)
  rescue
    e -> {:error, "#{inspect(source)}.findings/2 raised: #{Exception.message(e)}"}
  catch
    kind, value ->
      {:error, "#{inspect(source)}.findings/2 failed: #{Exception.format_banner(kind, value)}"}
  end

  defp check_findings({:ok, findings}, source) when is_list(findings) do
    if Enum.all?(findings, &is_struct(&1, Finding)),
      do: {:ok, findings},
      else: {:error, "#{inspect(source)}.findings/2 returned something other than findings"}
  end

  defp check_findings({:error, message}, _source) when is_binary(message), do: {:error, message}
  defp check_findings({:error, reason}, _source), do: {:error, inspect(reason)}

  defp check_findings(other, source) do
    {:error,
     "#{inspect(source)}.findings/2 returned #{inspect(other)}; expected {:ok, findings} or {:error, message}"}
  end

  defp base_outcome(rule, status, error) do
    %Outcome{rule: rule.name, policy: rule.policy, tier: rule.tier, status: status, error: error}
  end

  defp source_failed(rule, message),
    do: base_outcome(rule, Tier.status(rule.tier, true), message)

  defp rel_path(name), do: ".debt_ceiling/#{name}.txt"

  defp conflict_message(name),
    do: "#{rel_path(name)} has merge conflict markers; run mix debt_ceiling.update"

  defp fall_message(name),
    do: "uncommitted fall: run mix debt_ceiling and commit #{rel_path(name)}"
end
