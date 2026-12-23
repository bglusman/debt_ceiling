defmodule DebtCeiling.Runner.Base do
  @moduledoc false
  # The base side of a run (`--base REF`): the commit compared with, the files changed since it, the
  # base config's rules (for the lifecycle) and the base baselines, whose rows a grouped ceiling
  # compares group by group.
  #
  # Base baselines come from the base side's baseline files for every ceiling rule, whatever state the base
  # config is in: a branch can make the base config unreadable (say by deleting a module it calls), and
  # that must not turn the comparison off. The base config is used only for the lifecycle lists and to
  # see that a rule was absent (disabled) on the base side, which makes its stale baseline irrelevant.

  alias DebtCeiling.{BaseSide, Baseline, Config, Git, Rule}
  alias DebtCeiling.Runner.BaseConfig

  @enforce_keys [:ref, :commit, :mode, :behind?]
  defstruct [:ref, :commit, :mode, :behind?, :changed_files, config: :unknown, notes: []]

  @type t :: %__MODULE__{
          ref: String.t(),
          commit: Git.sha(),
          mode: :merge_ref | :merge_base,
          behind?: boolean,
          changed_files: [String.t()] | nil,
          config: BaseConfig.t() | :unknown,
          notes: [String.t()]
        }

  # A ceiling rule's base side: the base baseline; `:missing` for a new ceiling (absent from the base
  # config or another policy there, or no base baseline when the base config cannot be read);
  # `:missing_baseline` when the base config has the rule as a ceiling (or one it cannot build) but the
  # base side has no baseline for it; or `{:error, message}` when the base baseline cannot be read or
  # parsed (an error of the rule).
  @type total :: Baseline.t() | :missing | :missing_baseline | {:error, String.t()}

  @spec prepare(String.t(), String.t() | nil) :: {:ok, t() | nil} | {:error, String.t()}
  def prepare(_root, nil), do: {:ok, nil}

  def prepare(root, ref) do
    with {:ok, side} <- BaseSide.resolve(root, ref) do
      {changed_files, changed_notes} = changed_files(root, side)
      {config, config_notes} = BaseConfig.read(root, side.commit)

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
  # The base baseline (its rows, not only its total) of each ceiling rule (see `t:total/0`). Empty
  # without a base.
  @spec ceiling_totals(t() | nil, String.t(), [Rule.t()]) :: %{atom() => total()}
  def ceiling_totals(nil, _root, _rules), do: %{}

  def ceiling_totals(%__MODULE__{} = base, root, rules) do
    for rule <- rules, rule.policy == :ceiling, into: %{} do
      {rule.name, if(new_ceiling?(base, rule), do: :missing, else: base_total(root, base, rule))}
    end
  end

  @doc false
  @spec lifecycle(t() | nil, Config.t(), [Rule.t()], map()) :: %{
          new_rules: [atom()],
          removed_rules: [atom()],
          changed_rules: [atom()],
          missing_base_baselines: [atom()],
          changed_settings: [atom()],
          raised_allowances: [atom()]
        }
  def lifecycle(nil, _config, _rules, _totals),
    do: %{
      new_rules: [],
      removed_rules: [],
      changed_rules: [],
      missing_base_baselines: [],
      changed_settings: [],
      raised_allowances: []
    }

  def lifecycle(%__MODULE__{} = base, %Config{} = config, rules, totals) do
    new = for r <- rules, absent_on_base?(base, r) or totals[r.name] == :missing, do: r.name
    missing = for r <- rules, totals[r.name] == :missing_baseline, do: r.name

    case base.config do
      :unknown ->
        %{
          new_rules: new,
          removed_rules: [],
          changed_rules: [],
          missing_base_baselines: missing,
          changed_settings: [],
          raised_allowances: []
        }

      %{rules: base_rules} = base_config ->
        head_names = MapSet.new(config.rules, & &1.name)
        digests = Map.new(base_rules, fn {name, digest, _policy} -> {name, digest} end)

        %{
          new_rules: new,
          missing_base_baselines: missing,
          changed_settings: BaseConfig.changed_settings(base_config, config),
          raised_allowances: BaseConfig.raised_allowances(base_config, config),
          removed_rules:
            for({name, _, _} <- base_rules, not MapSet.member?(head_names, name), do: name),
          changed_rules:
            for(
              r <- rules,
              Map.has_key?(digests, r.name),
              BaseConfig.changed?(r, digests[r.name], base_config, config),
              do: r.name
            )
        }
    end
  end

  defp absent_on_base?(%__MODULE__{config: :unknown}, _rule), do: false

  defp absent_on_base?(%__MODULE__{config: %{rules: rules}}, rule),
    do: not List.keymember?(rules, rule.name, 0)

  # A ceiling rule absent from a readable base config, or there under another policy: a ledger or
  # signal rule has no baseline, and a stale file from an earlier ceiling is not its ceiling. A base
  # rule that could not be built has an unknown policy, so it is not new.
  defp new_ceiling?(%__MODULE__{config: :unknown}, _rule), do: false

  defp new_ceiling?(%__MODULE__{config: %{rules: rules}}, %Rule{} = rule) do
    case List.keyfind(rules, rule.name, 0) do
      nil -> true
      {_name, _digest, policy} -> policy not in [nil, :ceiling]
    end
  end

  # In CI (a merge ref) the PR's changes are its commits. Locally HEAD is read from the working tree, so
  # uncommitted and untracked files count as changed too.
  defp changed_files(root, %{mode: :merge_ref, commit: commit}),
    do: changed_files_result(Git.changed_files(root, commit, "HEAD"))

  defp changed_files(root, %{commit: commit}),
    do: changed_files_result(Git.working_tree_changes(root, commit))

  defp changed_files_result(result) do
    case result do
      {:ok, files} -> {files, []}
      {:error, message} -> {nil, ["could not list the files changed since the base: #{message}"]}
    end
  end

  # Any base baseline that cannot be read or parsed is an error of the rule, never a skipped
  # comparison: a branch could otherwise hide a rise behind a broken (or newer-format) base file.
  defp base_total(root, base, rule) do
    rel = Baseline.relative_path(rule.name)

    unreadable =
      "the base branch's #{rel} at #{String.slice(base.commit, 0, 12)} could not be read: "

    case Git.show(root, base.commit, rel) do
      :missing ->
        if base.config == :unknown, do: :missing, else: :missing_baseline

      {:ok, text} ->
        case Baseline.parse(text, rule.name) do
          {:ok, baseline} -> baseline
          {:error, :conflict} -> {:error, unreadable <> "it has merge conflict markers"}
          {:error, message} -> {:error, unreadable <> message}
        end

      {:error, message} ->
        {:error, unreadable <> message}
    end
  end
end
