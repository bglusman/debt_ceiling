defmodule DebtCeiling.Runner.BaseConfig do
  @moduledoc false
  # Reads the base side's `.debt_ceiling.exs` for the rule lifecycle: rule names and digests, and the
  # top-level paths and exclude.
  #
  # The config is evaluated in this process, with this checkout's code, and prints nothing: its output
  # goes to a temporary group leader and its diagnostics are captured, to be named in the note when the
  # evaluation fails. Writes to `:stderr` other than through warnings are not captured.
  #
  # A config that defines a module (`defmodule`, `defprotocol`, `defimpl`, called locally or through
  # `Kernel` in any spelling, or `Module.create`) is not evaluated, since the module would replace this
  # checkout's. A module defined less directly (`Code.eval_string/1` or `Code.require_file/1` in the
  # config, or a call through an alias of `Kernel`) is not detected.
  #
  # Without `paths:`, the base side's default paths come from the base commit's tree, while HEAD's come
  # from the working tree on disk (Config), by design. The disk follows symlinks and sees untracked
  # directories, so locally a symlinked or untracked `apps/<x>/lib` can list inheriting rules as changed.
  # CI checkouts hold only tracked files, so they are unaffected.
  #
  # A base rule whose source module no longer exists is still listed (as removed, or as changed when
  # HEAD keeps its name).

  alias DebtCeiling.{Config, Files, Git, Rule}

  @config_file ".debt_ceiling.exs"
  @module_definers [:defmodule, :defprotocol, :defimpl]

  # The base config's rules as `[{name, digest | nil, policy | nil}]` in config order (`nil`: the rule
  # could not be built), the `to:` of each rule's `allow_rise:` (`allowances`), its top-level `paths` and
  # `exclude`, normalised, and its debt settings.
  @type t :: %{
          rules: [{atom(), String.t() | nil, DebtCeiling.Rule.policy() | nil}],
          allowances: %{atom() => pos_integer()},
          paths: [String.t()],
          exclude: [String.t()],
          debt: %{strict: boolean(), deadlines: keyword(), debt_tags: [term()]}
        }

  # The top-level keys that decide what the rules on debt tags do.
  @debt_settings [:strict, :deadlines, :debt_tags]

  @doc false
  # The base config's summary, or `:unknown` with a note when it cannot be read.
  @spec read(String.t(), String.t()) :: {t() | :unknown, [String.t()]}
  def read(root, commit) do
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

  @doc false
  # A rule changed when its own definition did, or when it inherits a top-level setting that did:
  # `paths` when it has none of its own, and `exclude` always (a rule's excludes add to the config's).
  @spec changed?(Rule.t(), String.t() | nil, t(), Config.t()) :: boolean()
  def changed?(rule, base_digest, base_config, config) do
    base_digest != rule.digest or
      (is_nil(rule.paths) and base_config.paths != normalized(config.paths)) or
      base_config.exclude != normalized(config.exclude) or
      (rule.source == DebtCeiling.Sources.DebtTags and changed_settings(base_config, config) != [])
  end

  @doc false
  # The debt settings (`strict:`, `deadlines:`, `debt_tags:`) that differ between the base side and HEAD.
  # The order of keys and of tag entries is no difference.
  @spec changed_settings(t(), Config.t()) :: [:strict | :deadlines | :debt_tags]
  def changed_settings(base_config, %Config{} = config) do
    head = debt_settings(config)
    Enum.filter(@debt_settings, &(Map.fetch!(base_config.debt, &1) != Map.fetch!(head, &1)))
  end

  @doc false
  # The rules that allow a rise (`allow_rise:`) on HEAD where the base side's rule did not, or with a lower
  # `to:`: a reviewer should see that the rule got weaker. Lowering or removing one is not listed, nor is
  # a rule the base side does not have.
  @spec raised_allowances(t(), Config.t()) :: [atom()]
  def raised_allowances(%{rules: rules, allowances: base}, %Config{rules: head_rules}) do
    for rule <- head_rules,
        to = allowance(rule),
        List.keymember?(rules, rule.name, 0),
        to > Map.get(base, rule.name, 0),
        do: rule.name
  end

  defp allowance(%Rule{opts: opts}) do
    case Keyword.get(opts, :allow_rise) do
      allow when is_list(allow) -> Keyword.get(allow, :to)
      _ -> nil
    end
  end

  defp debt_settings(%Config{} = config) do
    %{
      strict: config.strict,
      deadlines: config.deadlines,
      debt_tags:
        config.debt_tags
        |> Enum.map(
          &{&1.target, &1.arities, &1.reason, &1.instead, &1.until, &1.strict, &1.on_due}
        )
        |> Enum.sort()
    }
  end

  defp normalized(entries),
    do: entries |> Enum.map(&Files.normalize/1) |> Enum.uniq() |> Enum.sort()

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

        {{:., _, [module, name]}, _meta, args} = node, found when is_list(args) ->
          {node, found or definer?(module_ref(module), name)}

        node, found ->
          {node, found}
      end)

    found?
  end

  defp definer?(Kernel, name), do: name in @module_definers
  defp definer?(Module, name), do: name == :create
  defp definer?(_module, _name), do: false

  # `Kernel`, `Elixir.Kernel` and `:"Elixir.Kernel"` are the same module (likewise `Module`).
  defp module_ref({:__aliases__, meta, [Elixir | parts]}),
    do: module_ref({:__aliases__, meta, parts})

  defp module_ref({:__aliases__, _meta, [:Kernel]}), do: Kernel
  defp module_ref({:__aliases__, _meta, [:Module]}), do: Module
  defp module_ref(module) when module in [Kernel, Module], do: module
  defp module_ref(_other), do: nil

  # Without `paths:`, Config defaults to the `<apps_path>/*/lib` directories it finds on disk, which are
  # HEAD's; the base side's defaults come from the base commit's tree instead.
  defp with_base_default_paths(keyword, root, commit) do
    if Keyword.keyword?(keyword) and not Keyword.has_key?(keyword, :paths) do
      with {:ok, paths} <- base_default_paths(root, commit),
           do: {:ok, Keyword.put(keyword, :paths, paths)}
    else
      {:ok, keyword}
    end
  end

  # The text of the base commit's `mix.exs` says where its umbrella's apps are, as Mix tells HEAD's.
  defp base_default_paths(root, commit) do
    with {:ok, layout} <- base_layout(root, commit),
         do: Config.default_paths(layout, &Git.ls_dirs(root, commit, &1))
  end

  defp base_layout(root, commit) do
    case Git.show(root, commit, "mix.exs") do
      {:ok, text} -> Config.apps_dir_of(text)
      :missing -> {:ok, {:guess, Config.default_apps_dir()}}
      {:error, _} = error -> error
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
        {:ok, summary(config, Enum.map(config.rules, &entry/1))}

      {:error, message} ->
        with {:ok, %Config{} = top} <- Config.from_keyword(Keyword.put(keyword, :rules, []), root),
             user_rules when is_list(user_rules) <- Keyword.get(keyword, :rules),
             true <- Keyword.keyword?(user_rules) do
          pack_digests = Enum.map(top.rules, &entry/1)
          rules = Enum.reduce(user_rules, pack_digests, &merge_rule(&1, &2, keyword, root))
          {:ok, summary(top, rules)}
        else
          _ -> {:error, message}
        end
    end
  end

  defp entry(%Rule{} = rule), do: {rule.name, rule.digest, rule.policy, allowance(rule)}

  defp summary(%Config{} = config, entries) do
    %{
      rules: Enum.map(entries, fn {name, digest, policy, _to} -> {name, digest, policy} end),
      allowances: for({name, _digest, _policy, to} <- entries, to, into: %{}, do: {name, to}),
      paths: normalized(config.paths),
      exclude: normalized(config.exclude),
      debt: debt_settings(config)
    }
  end

  # Mirrors Config: a user rule replaces a pack rule of the same name, and `name: false` disables it.
  defp merge_rule({name, false}, acc, _keyword, _root), do: List.keydelete(acc, name, 0)

  defp merge_rule({name, spec}, acc, keyword, root) do
    entry =
      with {:ok, config} <-
             Config.from_keyword(Keyword.put(keyword, :rules, [{name, spec}]), root),
           %Rule{} = rule <- Enum.find(config.rules, &(&1.name == name)) do
        entry(rule)
      else
        _ -> {name, nil, nil, nil}
      end

    List.keystore(acc, name, 0, entry)
  end
end
