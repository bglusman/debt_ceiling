defmodule DebtCeiling.Runner do
  @moduledoc """
  Runs the configured rules and returns a `DebtCeiling.Report`.

  It prints nothing itself, but a source may: `:debt_tags` compiles the project, and Mix prints that. The
  Mix tasks compile before the run, so that a file the compile generates counts for every rule; a caller
  of `run/2` that needs this does the same.

  Modes:

    * `:local` - writes a ceiling rule's baseline when its rows differ from the counts and the rule
      has neither a violation nor an error: the counted total is not above the committed one nor,
      with `base:`, the base side's, and the source and the base side's baseline could be read (a
      missing file is written on the same terms). Never raises a total.
    * `:check` - writes nothing. A committed total above the counted total is an uncommitted fall, committed
      rows that differ from the counts at the same total are a stale file, and a ceiling rule with no
      committed baseline would let a later branch seed a higher one: each fails the rule with a note
      (which names up to ten rows that changed), whatever the tier. So does a `:reviewed` rule's rise over
      the committed file (an uncommitted rise: the file is not the count, and a rise passes review
      with nothing in the diff); a hard rule's rise fails already, and an advisory rule's never does.
    * `:update` - writes every ceiling rule's counts, rises included, replacing a file with merge
      conflict markers or one that does not parse. The written baseline is what the rule is judged
      against, so only the base side can report the rise.

  Every finding a source returns is given a fingerprint (`DebtCeiling.Finding.assign_fingerprints/1`)
  unless it carries one.

  A ceiling rule with `group_by:` applies all of this to each group (each value of that key column)
  on its own: a group whose total rose is a violation even when the rule's total did not, so a local
  run writes nothing for the rule; a group the committed baseline lacks is seeded by a local run, and
  under `:check` it fails the rule, as does a group whose committed total is above its count, or
  committed rows without the column. A base baseline with rows without the column is compared on the
  rule's total. A finding key without the column fails the rule like a failing source.

  In `:local` and `:check` modes a baseline with merge conflict markers, or one that does not parse,
  fails its rule whatever the tier. A source that fails is an error, `:fail` for a hard rule and `:review`
  for any other, with its message in the outcome's `error`; it is never counted as zero findings, and no
  baseline is written for it. One that fails as the project does not compile fails the rule whatever its
  tier.

  A rule on `:debt_tags` with calls of a tag past its `until:` date fails when `on_due: :fail` applies to
  the tag, whatever its tier. That is neither a violation nor an error: a local run writes the baseline as
  it would without it, and an update does too, with the status `:review`.

  With `base:`, ceiling rules are also judged against the base side's committed totals (read from the
  base side's baseline files whatever state its config is in), and the report lists new, removed and
  changed rules, and rules the base config has but whose base baseline is missing. A base baseline git
  cannot read is an error, like a failing source.

  With `base:`, ledger rules compare HEAD's findings with the base side's, found by running the same
  source with HEAD's config on a temporary `git worktree` of the base commit under
  `_build/debt_ceiling/worktrees` (removed afterwards) and cached under `_build/debt_ceiling/cache/ledger`. A
  source that fails there, or a checkout that cannot be made, is an error too. Ledger
  sources that need compiled code (`needs: :compiled`) are refused, with or without a base.

  Options: `mode:` (default `:local`), `base:` (a git ref), `rules:` (names to run; writes apply only to
  them), `today:` (default `Date.utc_today/0`) and `config:` (a `DebtCeiling.Config` already loaded
  from `root`, used instead of reading `.debt_ceiling.exs` again).
  """

  alias DebtCeiling.{Config, Context, Deadlines, Files, Finding, Outcome, Report, Rule, Words}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Policy.{Ledger, Signal, Tier}
  alias DebtCeiling.Runner.{Base, FileKeys, LedgerBase, Once}
  alias DebtCeiling.Runner.Ceiling, as: RunnerCeiling
  alias DebtCeiling.Sources.DebtTags

  @modes [:local, :check, :update]
  @option_keys [:mode, :base, :rules, :today, :config]
  @no_config "No .debt_ceiling.exs found. Run `mix igniter.install debt_ceiling`, or create one (see the README)."

  @type opts :: [
          mode: :local | :check | :update,
          base: String.t() | nil,
          rules: [atom()] | nil,
          today: Date.t(),
          config: Config.t() | nil
        ]

  @doc false
  @spec no_config_message() :: String.t()
  def no_config_message, do: @no_config

  @doc false
  # What to say when `root` has no config. In an umbrella the config is at its root, not in each app.
  @spec missing_config_message(String.t()) :: String.t()
  def missing_config_message(root) do
    project = Paths.root()

    with {:ok, app} <- Paths.relative(root, project),
         true <- File.regular?(Path.join(project, ".debt_ceiling.exs")) do
      "No .debt_ceiling.exs found in #{app}, but the project it is part of has one: run this in #{project}."
    else
      _ -> no_config_message()
    end
  end

  @spec run(String.t(), opts()) :: {:ok, Report.t()} | {:error, String.t()}
  def run(root, opts \\ []) do
    root = Path.expand(root)

    with :ok <- validate_opts(opts),
         {:ok, config} <- load_config(root, opts[:config]),
         :ok <- check_config_root(config, root),
         {:ok, rules} <- select_rules(config, opts[:rules]),
         {:ok, base} <- one_line_error(Base.prepare(root, opts[:base])) do
      Once.scope(&{:ok, report(root, config, rules, base, &1, opts)})
    end
  end

  # What git says, or a ref the caller typed, may hold a line break: the task prints the error as it is.
  defp one_line_error({:error, message}) when is_binary(message),
    do: {:error, Words.escape_line(message)}

  defp one_line_error(other), do: other

  defp report(root, config, rules, base, once, opts) do
    base_totals = Base.ceiling_totals(base, root, rules)
    today = opts[:today] || Date.utc_today()

    # HEAD's context, without a rule.
    context = %Context{
      root: root,
      config: config,
      rule: nil,
      changed_files: base && base.changed_files,
      cache_dir: Path.join(root, "_build/debt_ceiling/cache"),
      today: today,
      once: once
    }

    plan(rules, context)

    {ledger_base, ledger_notes} =
      LedgerBase.findings(
        base,
        rules,
        context,
        fn rule, context ->
          with {:ok, findings, _notes} <- findings(rule, context), do: {:ok, findings}
        end,
        &plan/2
      )

    run = %{
      root: root,
      context: context,
      mode: Keyword.get(opts, :mode, :local),
      base: base,
      base_totals: base_totals,
      ledger_base: ledger_base,
      today: today
    }

    results = Enum.map(rules, &run_rule(&1, run))

    %Report{
      root: root,
      mode: run.mode,
      base: Base.info(base),
      outcomes: Enum.map(results, & &1.outcome),
      rules: Map.new(rules, &{&1.name, &1}),
      lifecycle: Base.lifecycle(base, config, rules, base_totals),
      overdue: Deadlines.overdue(Enum.map(results, & &1.debt)),
      written: for(%{written: written} when written != nil <- results, do: written),
      notes: if(base, do: base.notes ++ ledger_notes, else: []) ++ deadline_notes(config),
      today: run.today
    }
  end

  # Who asks for failing deadlines and has no rule that looks at them would never hear of it.
  defp deadline_notes(config) do
    if config.deadlines[:on_due] == :fail and
         not Enum.any?(config.rules, &(&1.source == DebtTags)),
       do: [
         "deadlines: [on_due: :fail] checks nothing: no rule has source: :debt_tags, which counts the " <>
           "calls of tagged code"
       ],
       else: []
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

      not (is_nil(opts[:config]) or is_struct(opts[:config], Config)) ->
        {:error, "config must be a DebtCeiling.Config, got: #{inspect(opts[:config])}"}

      true ->
        :ok
    end
  end

  defp check_config_root(%Config{root: config_root}, root) do
    if Path.expand(config_root) == root,
      do: :ok,
      else: {:error, "config root #{Path.expand(config_root)} does not match run root #{root}"}
  end

  defp load_config(_root, %Config{} = config), do: {:ok, config}

  defp load_config(root, nil) do
    case Config.load(root) do
      {:ok, config} -> {:ok, config}
      {:error, :not_found} -> {:error, missing_config_message(root)}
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
         "unknown rule #{Enum.map_join(unknown, ", ", &to_string/1)}; configured rules: " <>
           if(known == [], do: "(none)", else: Enum.map_join(known, ", ", &to_string/1))}
    end
  end

  # The rule's outcome, the `{rule, old, new}` it wrote (or nil) and, for a rule on debt tags, its
  # findings.
  defp run_rule(%Rule{} = rule, run) do
    if rule.policy == :ledger and Rule.compiled?(rule) do
      result({source_failed(rule, LedgerBase.compiled_message(rule)), nil})
    else
      case head_findings(rule, run.context) do
        {:ok, findings, notes} ->
          {outcome, written} = judge(rule, {:ok, findings}, run)
          debt = if rule.source == DebtTags, do: findings, else: []
          outcome = Deadlines.judge(outcome, debt, run.mode)
          result({%{outcome | notes: outcome.notes ++ notes}, written}, debt)

        # The tier is about debt, not about a project that is broken.
        {:error, {:not_compiled, message}} ->
          {outcome, written} = judge(rule, {:error, message}, run)
          result({%{outcome | status: :fail}, written})

        {:error, message} ->
          result(judge(rule, {:error, message}, run))
      end
    end
  end

  defp result({outcome, written}, debt \\ []),
    do: %{outcome: Outcome.settle_allowance(outcome), written: written, debt: debt}

  defp judge(%Rule{policy: :ceiling} = rule, head, run),
    do: RunnerCeiling.run(rule, run.mode, run.root, head, run.base_totals[rule.name])

  defp judge(%Rule{policy: :ledger} = rule, head, run) do
    with {:ok, findings} <- head,
         {:ok, base_findings, changed_files} <- ledger_base(rule, run) do
      {Ledger.evaluate(rule, findings, base_findings, changed_files), nil}
    else
      {:error, message} -> {source_failed(rule, message), nil}
    end
  end

  defp judge(%Rule{policy: :signal} = rule, head, _run) do
    case head do
      {:ok, findings} -> {Signal.evaluate(rule, findings), nil}
      {:error, message} -> {source_failed(rule, message), nil}
    end
  end

  # The base side of a ledger rule: its base findings and the files changed since the base, both nil
  # without a base (the ledger then reports HEAD alone).
  defp ledger_base(_rule, %{base: nil}), do: {:ok, nil, nil}

  defp ledger_base(rule, run) do
    with {:ok, base_findings} <- Map.fetch!(run.ledger_base, rule.name),
         do: {:ok, base_findings, run.base.changed_files}
  end

  # HEAD's findings, and the source's notes on them. A configured path that does not exist there fails
  # the rule, as does a project none of whose default paths exists (a typo or a renamed directory must
  # not count as a fall); the base side may lack a path HEAD added.
  defp head_findings(rule, %Context{} = context) do
    with :ok <- Files.check_paths(context.config, rule), do: findings(rule, context)
  end

  # Runs the rule's source in `context` (HEAD's or the base side's), on the rule's files there. The files
  # it reads and parses are kept for the rules that run after it (`Runner.Once`), and let go of when none
  # is left that may ask for them.
  defp findings(rule, %Context{} = context) do
    with {:ok, files} <- selected_files(rule, context) do
      planned = Once.begin(context.once, context.root, rule.name)

      try do
        with {:ok, findings, notes} <-
               call_source(rule.source, %{context | rule: rule, files: files}, rule.opts) do
          findings =
            findings |> FileKeys.drop_allowed(rule) |> FileKeys.drop_exempt(context.root, rule)

          {:ok, findings, notes}
        end
      after
        Once.finish(context.once, context.root, planned)
      end
    end
  end

  # The files the rule's source is given: its glob, the rule's paths, and what `allowed_in:` leaves.
  defp selected_files(rule, %Context{} = context) do
    with {:ok, glob} <- file_glob(rule),
         {:ok, files} <- rule_files(context, rule, glob),
         do: {:ok, FileKeys.allowed_out(files, rule)}
  end

  # Before the rules run: which files each will be given, so that what one reads is kept for the ones
  # that come after it and only for them. A rule that reads its files itself (regex), or needs none, plans
  # none; one whose files cannot be listed fails when it runs.
  defp plan(rules, %Context{once: once, root: root} = context) do
    for rule <- rules, not Rule.compiled?(rule), rule.source != DebtCeiling.Sources.Regex do
      with {:ok, files} <- selected_files(rule, context),
           do: Once.plan(once, root, rule.name, files)
    end

    :ok
  end

  # A directory that cannot be read has files that are not counted: the rule fails.
  defp rule_files(%Context{config: config, once: once}, rule, glob) do
    {:ok, Files.for_rule(config, rule, glob, Files.listed(config, rule, glob, once))}
  rescue
    e in Files.Error -> {:error, e.message}
  end

  @default_glob "**/*.{ex,exs}"

  # The source's `file_glob/1`, checked: a glob that does not parse would raise when files are selected.
  defp file_glob(%Rule{source: source, opts: opts}) do
    if function_exported?(source, :file_glob, 1) do
      glob = source.file_glob(opts)

      if is_binary(glob) and glob != "" and Files.validate_glob(glob) == :ok,
        do: {:ok, glob},
        else:
          {:error, "#{inspect(source)}.file_glob/1 returned #{inspect(glob)}; expected a glob"}
    else
      {:ok, @default_glob}
    end
  rescue
    e -> {:error, "#{inspect(source)}.file_glob/1 raised: #{Exception.message(e)}"}
  catch
    kind, value ->
      {:error, "#{inspect(source)}.file_glob/1 failed: #{Exception.format_banner(kind, value)}"}
  end

  defp call_source(source, context, opts) do
    source.findings(context, opts) |> check_findings(source)
  rescue
    e in Files.Error -> {:error, e.message}
    e -> {:error, "#{inspect(source)}.findings/2 raised: #{Exception.message(e)}"}
  catch
    kind, value ->
      {:error, "#{inspect(source)}.findings/2 failed: #{Exception.format_banner(kind, value)}"}
  end

  # Every finding leaves here with a key the policies can count (a non-empty list of strings), a count
  # (a non-negative integer) and a fingerprint (one the source gave is kept), whatever the policy.
  defp check_findings({:ok, findings}, source), do: check_findings({:ok, findings, []}, source)

  defp check_findings({:ok, findings, notes}, source) when is_list(findings) do
    cond do
      not Enum.all?(findings, &is_struct(&1, Finding)) ->
        {:error, "#{inspect(source)}.findings/2 returned something other than findings"}

      bad = Enum.find(findings, &(not key?(&1.key))) ->
        {:error,
         "#{inspect(source)}.findings/2 returned a finding whose key is not a non-empty list of " <>
           "strings: #{inspect(bad.key)}"}

      bad = Enum.find(findings, &(not line?(&1.line))) ->
        {:error,
         "#{inspect(source)}.findings/2 returned a finding whose line is not a number: " <>
           inspect(bad.line)}

      bad = Enum.find(findings, &(not count?(&1.count))) ->
        {:error,
         "#{inspect(source)}.findings/2 returned a finding whose count is not a non-negative " <>
           "integer: #{inspect(bad.count)}"}

      not (is_list(notes) and not List.improper?(notes) and Enum.all?(notes, &is_binary/1)) ->
        {:error,
         "#{inspect(source)}.findings/2 returned notes that are not a list of strings: " <>
           inspect(notes)}

      true ->
        {:ok, Finding.assign_fingerprints(findings), notes}
    end
  end

  defp check_findings({:error, message}, _source) when is_binary(message), do: {:error, message}

  # `DebtCeiling.Build`'s.
  defp check_findings({:error, {:not_compiled, message}} = error, _source)
       when is_binary(message),
       do: error

  defp check_findings({:error, reason}, _source), do: {:error, inspect(reason)}

  defp check_findings(other, source) do
    {:error,
     "#{inspect(source)}.findings/2 returned #{inspect(other)}; expected {:ok, findings}, {:ok, findings, notes} or {:error, message}"}
  end

  defp key?([_ | _] = key), do: not List.improper?(key) and Enum.all?(key, &is_binary/1)
  defp key?(_key), do: false

  defp count?(count), do: is_integer(count) and count >= 0

  defp line?(line), do: is_nil(line) or (is_integer(line) and line >= 0)

  defp base_outcome(rule, status, error) do
    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: status,
      error: error,
      reasons: [:error]
    }
  end

  defp source_failed(rule, message),
    do: base_outcome(rule, Tier.error_status(rule.tier), message)
end
