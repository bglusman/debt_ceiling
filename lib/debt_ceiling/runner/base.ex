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
  # evaluation fails. Writes to `:stderr` other than through warnings are not captured. A base rule whose
  # source module no longer exists is still listed (as removed, or as changed when HEAD keeps its name).

  alias DebtCeiling.{BaseSide, Baseline, Config, Files, Git, Rule}

  @config_file ".debt_ceiling.exs"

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

  # A ceiling rule's base total: a count, `:missing` for a new rule, `nil` when it cannot be compared
  # (a note says why) or `{:error, message}` when git could not read the file.
  @type total :: non_neg_integer() | :missing | nil | {:error, String.t()}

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
  # The base total of each ceiling rule (see `t:total/0`), with report notes. Empty without a base.
  @spec ceiling_totals(t() | nil, String.t(), [Rule.t()]) :: {%{atom() => total()}, [String.t()]}
  def ceiling_totals(nil, _root, _rules), do: {%{}, []}

  def ceiling_totals(%__MODULE__{} = base, root, rules) do
    {totals, notes} =
      rules
      |> Enum.filter(&(&1.policy == :ceiling))
      |> Enum.map_reduce([], fn rule, notes ->
        {total, new_notes} =
          if absent_on_base?(base, rule), do: {:missing, []}, else: base_total(root, base, rule)

        {{rule.name, total}, notes ++ new_notes}
      end)

    {Map.new(totals), notes}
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

  defp base_total(root, base, rule) do
    rel = ".debt_ceiling/#{rule.name}.txt"
    skipped = "; #{rule.name} is not compared with the base"

    case Git.show(root, base.commit, rel) do
      :missing ->
        {:missing, []}

      {:ok, text} ->
        case Baseline.parse(text, rule.name) do
          {:ok, baseline} ->
            {Baseline.total(baseline), []}

          {:error, :conflict} ->
            {nil, ["the base branch's #{rel} has merge conflict markers" <> skipped]}

          {:error, message} ->
            {nil, ["the base branch's #{rel} could not be read: #{message}" <> skipped]}
        end

      {:error, message} ->
        {{:error, "the base branch's #{rel} could not be read: #{message}"}, []}
    end
  end

  defp base_config(root, commit) do
    with {:ok, text} <- show_config(root, commit),
         {:ok, keyword} <- eval(text),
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
