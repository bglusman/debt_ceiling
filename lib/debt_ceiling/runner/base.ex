defmodule DebtCeiling.Runner.Base do
  @moduledoc false
  # The base side of a run (`--base REF`): the commit compared with, the files changed since it, the
  # base config's rules (for the lifecycle) and the base baselines' totals.
  #
  # The base config is only read for rule names and digests. It is evaluated in this process, with this
  # checkout's code, so a base rule whose source module no longer exists is still listed (as removed,
  # or as changed when HEAD keeps its name).

  alias DebtCeiling.{BaseSide, Baseline, Config, Git, Rule}

  @config_file ".debt_ceiling.exs"

  @enforce_keys [:ref, :commit, :mode, :behind?]
  defstruct [:ref, :commit, :mode, :behind?, :changed_files, rules: :unknown, notes: []]

  # `rules` is `[{name, digest | nil}]` in base config order (`nil`: the rule could not be built), or
  # `:unknown` when the base config could not be read, which makes every rule new.
  @type t :: %__MODULE__{
          ref: String.t(),
          commit: Git.sha(),
          mode: :merge_ref | :merge_base,
          behind?: boolean,
          changed_files: [String.t()] | nil,
          rules: [{atom(), String.t() | nil}] | :unknown,
          notes: [String.t()]
        }

  @spec prepare(String.t(), String.t() | nil) :: {:ok, t() | nil} | {:error, String.t()}
  def prepare(_root, nil), do: {:ok, nil}

  def prepare(root, ref) do
    with {:ok, side} <- BaseSide.resolve(root, ref) do
      {changed_files, changed_notes} = changed_files(root, side.commit)
      {rules, config_notes} = base_rules(root, side.commit)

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
         rules: rules,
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
  # The base total of each ceiling rule: an integer, `:missing` for a new rule, or `nil` (with a note)
  # when the base baseline cannot be read. Empty without a base.
  @spec ceiling_totals(t() | nil, String.t(), [Rule.t()]) ::
          {%{atom() => non_neg_integer() | :missing | nil}, [String.t()]}
  def ceiling_totals(nil, _root, _rules), do: {%{}, []}

  def ceiling_totals(%__MODULE__{} = base, root, rules) do
    {totals, notes} =
      rules
      |> Enum.filter(&(&1.policy == :ceiling))
      |> Enum.map_reduce([], fn rule, notes ->
        {total, new_notes} =
          if in_base_config?(base, rule), do: base_total(root, base, rule), else: {:missing, []}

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

  def lifecycle(%__MODULE__{rules: base_rules} = base, %Config{} = config, rules, totals) do
    head_names = MapSet.new(config.rules, & &1.name)
    base_digests = if base_rules == :unknown, do: %{}, else: Map.new(base_rules)

    %{
      new_rules:
        for(
          r <- rules,
          not in_base_config?(base, r) or Map.get(totals, r.name) == :missing,
          do: r.name
        ),
      removed_rules:
        if(base_rules == :unknown,
          do: [],
          else: for({name, _} <- base_rules, not MapSet.member?(head_names, name), do: name)
        ),
      changed_rules:
        for(
          r <- rules,
          Map.has_key?(base_digests, r.name),
          base_digests[r.name] != r.digest,
          do: r.name
        )
    }
  end

  defp in_base_config?(%__MODULE__{rules: :unknown}, _rule), do: false
  defp in_base_config?(%__MODULE__{rules: rules}, rule), do: List.keymember?(rules, rule.name, 0)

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
        {nil, ["the base branch's #{rel} could not be read: #{message}" <> skipped]}
    end
  end

  defp base_rules(root, commit) do
    with {:ok, text} <- show_config(root, commit),
         {:ok, keyword} <- eval(text),
         {:ok, rules} <- rule_digests(keyword, root) do
      {rules, []}
    else
      {:error, reason} ->
        {:unknown,
         [
           "could not read the base branch's #{@config_file}: #{reason}; every rule is treated as new"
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

  defp eval(text) do
    case Code.eval_string(text, [], file: "#{@config_file} (base)") do
      {keyword, _binding} when is_list(keyword) -> {:ok, keyword}
      {other, _binding} -> {:error, "must return a keyword list, got: #{inspect(other)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, value -> {:error, Exception.format_banner(kind, value)}
  end

  # The whole config when it builds; otherwise rule by rule, so that a rule that cannot be built (say its
  # source module is gone) still has a name. A config whose top level is invalid is unreadable.
  defp rule_digests(keyword, root) do
    case Config.from_keyword(keyword, root) do
      {:ok, config} ->
        {:ok, Enum.map(config.rules, &{&1.name, &1.digest})}

      {:error, message} ->
        with {:ok, %Config{rules: pack_rules}} <-
               Config.from_keyword(Keyword.put(keyword, :rules, []), root),
             user_rules when is_list(user_rules) <- Keyword.get(keyword, :rules),
             true <- Keyword.keyword?(user_rules) do
          pack_digests = Enum.map(pack_rules, &{&1.name, &1.digest})
          {:ok, Enum.reduce(user_rules, pack_digests, &merge_rule(&1, &2, keyword, root))}
        else
          _ -> {:error, message}
        end
    end
  end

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
