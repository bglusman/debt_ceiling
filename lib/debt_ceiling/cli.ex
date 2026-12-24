defmodule DebtCeiling.CLI do
  @moduledoc false
  # Shared plumbing for the Mix tasks: option parsing, the project root, output and exit status.
  # All output goes through `Mix.shell/0`; every error ends the task with `exit({:shutdown, 1})`.

  alias DebtCeiling.{Baseline, Build, Config, Format, Report, Rule, Runner}

  @doc "The project root: the current directory."
  @spec root() :: String.t()
  def root, do: File.cwd!()

  @doc """
  Makes the project's code available to the run: its dependencies' load paths, and the project
  compiled when a rule in `.debt_ceiling.exs` is on a source module of the project's own (one in `lib/`
  is not there on a fresh checkout, and a stale one would run old code). The built-in sources do not
  need that to be configured (`run_report!/1` compiles for the one that reads compiled code). The config
  is parsed first: any `source:` whose value is not a built-in one, written literally, compiles the
  project. When the rules are not written out as a list (the config may build them from another file), it
  is evaluated, and a source it resolves to that is not loaded, or is not a dependency's, compiles the
  project; the run then evaluates it once more. A config that does not parse or evaluate compiles
  nothing; the run reports it.

  Warnings are not errors in that compile, whatever the project's `elixirc_options`: a new call of a
  strict debt tag would fail it before `mix debt_ceiling.update` could record an agreed rise.

  `run_task` runs a Mix task by name with arguments.
  """
  @spec prepare_project((String.t(), [String.t()] -> term()), String.t()) :: :ok
  def prepare_project(run_task \\ &Mix.Task.run/2, root \\ root()) do
    run_task.("loadpaths", [])
    if own_sources?(root), do: run_task.("compile", ["--no-warnings-as-errors", "--debt-quiet"])
    :ok
  end

  # Literal `source:` values first (no evaluation). A config whose rules are not written out as a list
  # (it may build them from another file) is evaluated, and the sources it resolves to are asked. That
  # evaluation is one more than the run's, so a config that writes its rules out is not evaluated.
  defp own_sources?(root) do
    case parse(root) do
      {:ok, ast} ->
        literal_own_source?(ast) or (not literal_rules?(ast) and resolved_own_source?(root))

      :error ->
        false
    end
  end

  defp parse(root) do
    with {:ok, text} <- File.read(Path.join(root, ".debt_ceiling.exs")),
         {:ok, ast} <- Code.string_to_quoted(text) do
      {:ok, ast}
    else
      _ -> :error
    end
  end

  defp literal_own_source?(ast) do
    {_ast, own?} =
      Macro.prewalk(ast, false, fn
        {:source, value} = node, own? -> {node, own? or not builtin_source?(value)}
        node, own? -> {node, own?}
      end)

    own?
  end

  # The config ends in a keyword list whose `rules:` is a list of rules written out: its `source:` values
  # are all there is to read.
  defp literal_rules?(ast) do
    case last_expression(ast) do
      config when is_list(config) ->
        Enum.all?(config, fn
          {:rules, rules} -> literal_rules_list?(rules)
          {key, _value} -> is_atom(key)
          _ -> false
        end)

      _ ->
        false
    end
  end

  defp last_expression({:__block__, _, [_ | _] = expressions}), do: List.last(expressions)
  defp last_expression(ast), do: ast

  defp literal_rules_list?(rules) when is_list(rules) do
    Enum.all?(rules, fn
      {name, spec} -> is_atom(name) and (is_list(spec) or spec == false)
      _ -> false
    end)
  end

  defp literal_rules_list?(_), do: false

  # A source module that is not loaded (a fresh checkout) or is one of the project's own (the loaded
  # code may be stale). One of a dependency, whose code is there, needs nothing from the project.
  defp resolved_own_source?(root) do
    case Config.own_source_modules(root) do
      {:ok, modules} ->
        Enum.any?(modules, &project_module?/1)

      :error ->
        false
    end
  end

  defp project_module?(module) do
    case :code.which(module) do
      path when is_list(path) ->
        app = path |> Path.dirname() |> Path.dirname() |> Path.basename()
        not Enum.any?(Mix.Project.deps_paths(), fn {dep, _} -> Atom.to_string(dep) == app end)

      :non_existing ->
        true

      _ ->
        false
    end
  end

  defp builtin_source?({:__aliases__, _, parts}) when is_list(parts) do
    parts = with [:"Elixir" | rest] <- parts, do: rest
    Enum.all?(parts, &is_atom/1) and Config.builtin_source?(Module.concat(parts))
  end

  # A plain atom that is no built-in source is a typo, which the config's error names: nothing to compile.
  defp builtin_source?(value),
    do: is_atom(value) and not String.starts_with?(Atom.to_string(value), "Elixir.")

  @doc "Parses `args` against `switches` (strict); a stray argument is an error."
  @spec parse!([String.t()], keyword()) :: {keyword(), []}
  def parse!(args, switches) do
    case parse_with_args!(args, switches) do
      {opts, []} ->
        {opts, []}

      {_opts, [arg | _]} ->
        fail!("unexpected argument #{inspect(arg)}; #{valid_switches(switches)}")
    end
  end

  @doc "Like `parse!/2`, but returns the positional arguments."
  @spec parse_with_args!([String.t()], keyword()) :: {keyword(), [String.t()]}
  def parse_with_args!(args, switches) do
    case OptionParser.parse(args, strict: switches) do
      {opts, positional, []} ->
        {opts, positional}

      {_opts, _args, invalid} ->
        fail!(invalid_switches(invalid, switches))
    end
  end

  @doc """
  The runner options for the rules given with `--rule`: `[]` when there are none, otherwise the
  names resolved against the configured rules by string comparison (no atom is made from input) and
  the config they were resolved in, so the run does not load it again.
  """
  @spec rule_opts(keyword()) :: keyword()
  def rule_opts(opts) do
    case Keyword.get_values(opts, :rule) do
      [] -> []
      names -> resolve_rules(names)
    end
  end

  defp resolve_rules(names) do
    config = load_config!()
    known = Map.new(config.rules, &{Atom.to_string(&1.name), &1.name})

    case Enum.uniq(names) -- Map.keys(known) do
      [] ->
        [rules: Enum.map(names, &Map.fetch!(known, &1)), config: config]

      unknown ->
        fail!(
          "unknown rule #{Enum.join(unknown, ", ")}; configured rules: " <>
            if(known == %{},
              do: "(none)",
              else: known |> Map.keys() |> Enum.sort() |> Enum.join(", ")
            )
        )
    end
  end

  @doc "Loads the config, ending the task with the no-config message when there is none."
  @spec load_config!() :: Config.t()
  def load_config! do
    case Config.load(root()) do
      {:ok, config} -> config
      {:error, :not_found} -> fail!(Runner.missing_config_message(root()))
      {:error, message} -> fail!(message)
    end
  end

  @doc "The `--today` date, `nil` when not given."
  @spec today!(keyword()) :: Date.t() | nil
  def today!(opts) do
    case opts[:today] do
      nil ->
        nil

      text ->
        case Date.from_iso8601(text) do
          {:ok, date} -> date
          {:error, _} -> fail!("--today must be a date like 2026-01-31, got: #{inspect(text)}")
        end
    end
  end

  @doc """
  Runs the rules at the project root; an error ends the task.

  When one of them needs compiled code, wherever the config has it from, the project is compiled before
  any rule runs: a file that the compile generates then counts for all of them. A project that does not
  compile ends the task, whatever the rule's tier, with nothing written.
  """
  @spec run_report!(keyword()) :: Report.t()
  def run_report!(run_opts) do
    config = run_opts[:config] || load_config!()
    names = run_opts[:rules]
    rules = Enum.filter(config.rules, &(names == nil or &1.name in names))

    if Enum.any?(rules, &Rule.compiled?/1) do
      with {:error, {:not_compiled, message}} <- Build.compile(), do: fail!(message)
    end

    case Runner.run(root(), Keyword.put(run_opts, :config, config)) do
      {:ok, %Report{} = report} -> report
      {:error, message} -> fail!(message)
    end
  end

  @doc """
  Prints the terminal report, and what to run for the same counts when another environment, or none in
  `MIX_ENV`, may give others.
  """
  @spec print_report(Report.t()) :: :ok
  def print_report(%Report{} = report) do
    Mix.shell().info(IO.iodata_to_binary(Format.Terminal.render(report)))
    if text = environment(report), do: Mix.shell().info(text)
    :ok
  end

  # A rule on compiled code counts what the environment compiles. The others count the same in all, but
  # where `MIX_ENV` is set, the task may not be there without it.
  defp environment(%Report{outcomes: outcomes, rules: rules}) do
    set? = System.get_env("MIX_ENV", "") != ""
    command = "MIX_ENV=#{Mix.env()} mix debt_ceiling"
    counted = Enum.filter(outcomes, &(&1.error == nil))
    {compiled, others} = Enum.split_with(counted, &compiled?(rules[&1.rule]))

    cond do
      Enum.any?(compiled, &(gone?(&1) or (set? and &1.status != :pass))) ->
        "Counted in MIX_ENV=#{Mix.env()}. If your own run counts differently, use #{command}."

      set? and Enum.any?(others, &(&1.status == :fail)) ->
        "To run this yourself, use #{command}."

      true ->
        nil
    end
  end

  defp compiled?(rule), do: rule != nil and Rule.compiled?(rule)
  defp gone?(outcome), do: Enum.any?(outcome.groups, &(&1.status == :gone))

  @doc "Prints a line for each baseline the run wrote."
  @spec print_written(Report.t()) :: :ok
  def print_written(%Report{written: written}) do
    for {rule, old, new} <- written do
      Mix.shell().info(
        "Updated #{Baseline.relative_path(rule)} (#{old || "none"} -> #{new}). Commit this change."
      )
    end

    :ok
  end

  @doc "Returns on exit status 0; exits `{:shutdown, 1}` otherwise."
  @spec finish(Report.t()) :: :ok
  def finish(%Report{} = report) do
    case Report.exit_status(report) do
      0 -> :ok
      1 -> exit({:shutdown, 1})
    end
  end

  @doc "Prints `message` as an error and exits `{:shutdown, 1}`."
  @spec fail!(String.t()) :: no_return()
  def fail!(message) do
    Mix.shell().error(DebtCeiling.Words.escape_lines(message))
    exit({:shutdown, 1})
  end

  # A switch of the task that has no value, or one it cannot take, is not the same as one it has not got.
  defp invalid_switches(invalid, switches) do
    known = Map.new(switches, fn {name, type} -> {to_string(name), type} end)

    problems =
      for {name, value} <- invalid do
        key = name |> String.trim_leading("-") |> String.replace("-", "_")

        case Map.fetch(known, key) do
          {:ok, type} when type in [:boolean, :count] ->
            "#{name} takes no value, got: #{inspect(value)}"

          {:ok, _type} when is_nil(value) ->
            "#{name} needs a value"

          {:ok, _type} ->
            "#{name} cannot take #{inspect(value)}"

          :error ->
            "unknown switch #{name}"
        end
      end

    Enum.join(problems, "; ") <> "; #{valid_switches(switches)}"
  end

  defp valid_switches(switches),
    do: "valid switches: " <> Enum.map_join(Keyword.keys(switches), ", ", &switch_name/1)

  defp switch_name(name), do: "--" <> String.replace(to_string(name), "_", "-")
end
