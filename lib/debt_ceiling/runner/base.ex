defmodule DebtCeiling.Runner.Base do
  @moduledoc false
  # The base side of a run (`--base REF`): the commit compared with, the files changed since it, the
  # base config's rules (for the lifecycle) and the base baselines' totals.
  #
  # Base totals come from the base side's baseline files for every ceiling rule, whatever state the base
  # config is in: a branch can make the base config unreadable (say by deleting a module it calls), and
  # that must not turn the comparison off. The base config is used only for the lifecycle lists and to
  # see that a rule was absent (disabled) on the base side, which makes its stale baseline irrelevant.
  #
  # The config is evaluated in this process, with this checkout's code, and prints nothing: its output
  # goes to a temporary group leader and its diagnostics are captured, to be named in the note when the
  # evaluation fails. Writes to `:stderr` other than through warnings are not captured. A config that
  # defines a module (`defmodule`, `defprotocol`, `defimpl`, `Module.create`) is not evaluated, since the
  # module would replace this checkout's. Without `paths:`, the base side's default paths come from the
  # base commit's tree. A base rule whose source module no longer exists is still listed (as removed, or
  # as changed when HEAD keeps its name).

  alias DebtCeiling.{BaseSide, Baseline, Config, Files, Git, Rule}

  @config_file ".debt_ceiling.exs"
  @module_definers [:defmodule, :defprotocol, :defimpl]

  @enforce_keys [:ref, :commit, :mode, :behind?]
  defstruct [:ref, :commit, :mode, :behind?, :changed_files, config: :unknown, notes: []]

  # `config` is `:unknown` when the base config could not be read, otherwise its rules as
  # `[{name, digest | nil}]` in config order (`nil`: the rule could not be built) and its top-level
  # `paths` and `exclude`, normalised.
  @type base_config :: %{
          rules: [{atom(), String.t() | nil}],
          paths: [String.t()],
          exclude: [String.t()]
        }

  @type t :: %__MODULE__{
          ref: String.t(),
          commit: Git.sha(),
          mode: :merge_ref | :merge_base,
          behind?: boolean,
          changed_files: [String.t()] | nil,
          config: base_config() | :unknown,
          notes: [String.t()]
        }

  # A ceiling rule's base total: a count, `:missing` for a new rule, or `{:error, message}` when the base
  # baseline cannot be read or parsed (a violation at the rule's tier).
  @type total :: non_neg_integer() | :missing | {:error, String.t()}

  @spec prepare(String.t(), String.t() | nil) :: {:ok, t() | nil} | {:error, String.t()}
  def prepare(_root, nil), do: {:ok, nil}

  def prepare(root, ref) do
    with {:ok, side} <- BaseSide.resolve(root, ref) do
      {changed_files, changed_notes} = changed_files(root, side.commit)
      {config, config_notes} = base_config(root, side.commit)

      behind_notes =
        if side.behind?,
          do: ["your branch is behind #{ref}; totals compare with the merge base"],
          else: []

      {:ok,
       %__MODULE__{
         ref: ref,
         commit: side.commit,
         mode: side.mode,
         behind?: side.behind?,
         changed_files: changed_files,
         config: config,
         notes: behind_notes ++ changed_notes ++ config_notes
       }}
    end
  end

  @doc false
  @spec info(t() | nil) :: map() | nil
  def info(nil), do: nil

  def info(%__MODULE__{} = b),
    do: %{ref: b.ref, commit: b.commit, mode: b.mode, behind?: b.behind?}

  @doc false
  # The base total of each ceiling rule (see `t:total/0`). Empty without a base.
  @spec ceiling_totals(t() | nil, String.t(), [Rule.t()]) :: %{atom() => total()}
  def ceiling_totals(nil, _root, _rules), do: %{}

  def ceiling_totals(%__MODULE__{} = base, root, rules) do
    for rule <- rules, rule.policy == :ceiling, into: %{} do
      {rule.name,
       if(absent_on_base?(base, rule), do: :missing, else: base_total(root, base, rule))}
    end
  end

  @doc false
  @spec lifecycle(t() | nil, Config.t(), [Rule.t()], map()) :: %{
          new_rules: [atom()],
          removed_rules: [atom()],
          changed_rules: [atom()]
        }
  def lifecycle(nil, _config, _rules, _totals),
    do: %{new_rules: [], removed_rules: [], changed_rules: []}

  def lifecycle(%__MODULE__{} = base, %Config{} = config, rules, totals) do
    new = for r <- rules, absent_on_base?(base, r) or totals[r.name] == :missing, do: r.name

    case base.config do
      :unknown ->
        %{new_rules: new, removed_rules: [], changed_rules: []}

      %{rules: base_rules} = base_config ->
        head_names = MapSet.new(config.rules, & &1.name)
        digests = Map.new(base_rules)

        %{
          new_rules: new,
          removed_rules:
            for({name, _} <- base_rules, not MapSet.member?(head_names, name), do: name),
          changed_rules:
            for(
              r <- rules,
              Map.has_key?(digests, r.name),
              changed?(r, digests[r.name], base_config, config),
              do: r.name
            )
        }
    end
  end

  # A rule changed when its own definition did, or when it inherits a top-level setting that did:
  # `paths` when it has none of its own, and `exclude` always (a rule's excludes add to the config's).
  defp changed?(rule, base_digest, base_config, config) do
    base_digest != rule.digest or
      (is_nil(rule.paths) and base_config.paths != normalized(config.paths)) or
      base_config.exclude != normalized(config.exclude)
  end

  defp normalized(entries),
    do: entries |> Enum.map(&Files.normalize/1) |> Enum.uniq() |> Enum.sort()

  defp absent_on_base?(%__MODULE__{config: :unknown}, _rule), do: false

  defp absent_on_base?(%__MODULE__{config: %{rules: rules}}, rule),
    do: not List.keymember?(rules, rule.name, 0)

  defp changed_files(root, commit) do
    case Git.changed_files(root, commit, "HEAD") do
      {:ok, files} -> {files, []}
      {:error, message} -> {nil, ["could not list the files changed since the base: #{message}"]}
    end
  end

  # Any base baseline that cannot be read or parsed is an error at the rule's tier, never a skipped
  # comparison: a branch could otherwise hide a rise behind a broken (or newer-format) base file.
  defp base_total(root, base, rule) do
    rel = ".debt_ceiling/#{rule.name}.txt"

    unreadable =
      "the base branch's #{rel} at #{String.slice(base.commit, 0, 12)} could not be read: "

    case Git.show(root, base.commit, rel) do
      :missing ->
        :missing

      {:ok, text} ->
        case Baseline.parse(text, rule.name) do
          {:ok, baseline} -> Baseline.total(baseline)
          {:error, :conflict} -> {:error, unreadable <> "it has merge conflict markers"}
          {:error, message} -> {:error, unreadable <> message}
        end

      {:error, message} ->
        {:error, unreadable <> message}
    end
  end

  defp base_config(root, commit) do
    with {:ok, text} <- show_config(root, commit),
         :ok <- refuse_module_definitions(text),
         {:ok, keyword} <- eval(text),
         {:ok, keyword} <- with_base_default_paths(keyword, root, commit),
         {:ok, config} <- read_config(keyword, root) do
      {config, []}
    else
      {:error, reason} ->
        {:unknown,
         [
           "could not read the base branch's #{@config_file}: #{reason}; rule changes cannot be listed"
         ]}
    end
  end

  defp show_config(root, commit) do
    case Git.show(root, commit, @config_file) do
      {:ok, text} -> {:ok, text}
      :missing -> {:error, "not found at #{String.slice(commit, 0, 12)}"}
      {:error, _} = error -> error
    end
  end

  # A module defined by the base config would replace this checkout's module of the same name for the
  # rest of the run, so such a config is not evaluated. Text that does not parse is evaluated, which
  # runs nothing and reports the syntax error.
  defp refuse_module_definitions(text) do
    with {:ok, ast} <- Code.string_to_quoted(text),
         true <- defines_module?(ast) do
      {:error,
       "it defines a module, which would replace this checkout's code, so it is not evaluated"}
    else
      _ -> :ok
    end
  end

  defp defines_module?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {name, _meta, args} = node, _found when name in @module_definers and is_list(args) ->
          {node, true}

        {{:., _, [{:__aliases__, _, [:Module]}, :create]}, _meta, _args} = node, _found ->
          {node, true}

        node, found ->
          {node, found}
      end)

    found?
  end

  # Without `paths:`, Config defaults to the `apps/*/lib` directories it finds on disk, which are HEAD's;
  # the base side's defaults come from the base commit's tree instead.
  defp with_base_default_paths(keyword, root, commit) do
    if Keyword.keyword?(keyword) and not Keyword.has_key?(keyword, :paths) do
      with {:ok, paths} <- base_default_paths(root, commit),
           do: {:ok, Keyword.put(keyword, :paths, paths)}
    else
      {:ok, keyword}
    end
  end

  defp base_default_paths(root, commit) do
    with {:ok, apps} <- Git.ls_dirs(root, commit, "apps") do
      apps
      |> Enum.reduce_while({:ok, []}, fn app, {:ok, acc} ->
        case Git.ls_dirs(root, commit, app) do
          {:ok, dirs} ->
            {:cont, {:ok, if("#{app}/lib" in dirs, do: acc ++ ["#{app}/lib"], else: acc)}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, []} -> {:ok, ["lib"]}
        other -> other
      end
    end
  end

  # Evaluates with output and diagnostics captured; the diagnostics are named only on failure.
  defp eval(text) do
    {:ok, io} = StringIO.open("")
    leader = Process.group_leader()
    Process.group_leader(self(), io)

    try do
      case Code.with_diagnostics(fn -> Config.eval_string(text, "#{@config_file} (base)") end) do
        {{:ok, keyword}, _diagnostics} -> {:ok, keyword}
        {{:error, message}, []} -> {:error, message}
        {{:error, message}, diagnostics} -> {:error, message <> diagnostics_text(diagnostics)}
      end
    after
      Process.group_leader(self(), leader)
      StringIO.close(io)
    end
  end

  defp diagnostics_text(diagnostics) do
    " (diagnostics: " <>
      Enum.map_join(diagnostics, "; ", fn d -> "#{line(d.position)}#{d.message}" end) <> ")"
  end

  defp line({line, _column}), do: "line #{line}: "
  defp line(line) when is_integer(line) and line > 0, do: "line #{line}: "
  defp line(_), do: ""

  # The whole config when it builds; otherwise rule by rule, so that a rule that cannot be built (say its
  # source module is gone) still has a name. A config whose top level is invalid is unreadable.
  defp read_config(keyword, root) do
    case Config.from_keyword(keyword, root) do
      {:ok, config} ->
        {:ok, summary(config, Enum.map(config.rules, &{&1.name, &1.digest}))}

      {:error, message} ->
        with {:ok, %Config{} = top} <- Config.from_keyword(Keyword.put(keyword, :rules, []), root),
             user_rules when is_list(user_rules) <- Keyword.get(keyword, :rules),
             true <- Keyword.keyword?(user_rules) do
          pack_digests = Enum.map(top.rules, &{&1.name, &1.digest})
          rules = Enum.reduce(user_rules, pack_digests, &merge_rule(&1, &2, keyword, root))
          {:ok, summary(top, rules)}
        else
          _ -> {:error, message}
        end
    end
  end

  defp summary(%Config{} = config, rules),
    do: %{rules: rules, paths: normalized(config.paths), exclude: normalized(config.exclude)}

  # Mirrors Config: a user rule replaces a pack rule of the same name, and `name: false` disables it.
  defp merge_rule({name, false}, acc, _keyword, _root), do: List.keydelete(acc, name, 0)

  defp merge_rule({name, spec}, acc, keyword, root) do
    digest =
      case Config.from_keyword(Keyword.put(keyword, :rules, [{name, spec}]), root) do
        {:ok, config} -> Enum.find_value(config.rules, &(&1.name == name && &1.digest))
        {:error, _} -> nil
      end

    List.keystore(acc, name, 0, {name, digest})
  end
end
