defmodule DebtCeiling.Runner.LedgerBase do
  @moduledoc false
  # The base side of ledger rules: each rule's source is run on a temporary
  # checkout of the base commit with HEAD's rule and config; only the root changes. The base side sees
  # the whole project (`changed_files: nil`); a rule's `scope: :changed` is applied to both sides by the
  # ledger policy, so the base findings depend only on the base tree and the rule and can be cached.
  #
  # Findings are cached as ETF at `_build/debt_ceiling/cache/ledger/<tree>-<version>-<digest>.etf`:
  # the base commit's tree, the source's `version/0` (1 without one) and a digest of the package
  # version, the rule's name and definition (`Rule.digest`, which leaves out the name that findings
  # carry) and the config apart from its root and rules (paths, exclude, packs, warnings, debt tags,
  # deadlines). `today` is not in the key: ledger findings must not depend on it (see
  # `DebtCeiling.Source`). One checkout serves every rule that misses the cache, and none is made when
  # every rule hits. Findings are cached only when the checkout is unchanged after the sources ran;
  # otherwise they are used for this run and a note says they were not cached. Each cache write deletes
  # ledger cache files older than 30 days (only under `cache/ledger`: the rest of `cache_dir` belongs
  # to sources).

  alias DebtCeiling.{Config, Context, Finding, Git, Rule, Worktree}
  alias DebtCeiling.Runner.Base, as: RunnerBase

  @type result :: {:ok, [Finding.t()]} | {:error, String.t()}

  @doc false
  # True for a rule whose source needs compiled code, which a base checkout does not have.
  @spec compiled?(Rule.t()) :: boolean()
  def compiled?(%Rule{source: source}) do
    Code.ensure_loaded?(source) and function_exported?(source, :needs, 0) and
      source.needs() == :compiled
  end

  @doc false
  @spec compiled_message(Rule.t()) :: String.t()
  def compiled_message(%Rule{name: name}),
    do: "#{name}: compiled ledger sources are not supported in 0.1.0"

  @doc false
  # The base findings of each ledger rule that can run (by name), and notes for the report. `context`
  # is HEAD's context without a rule; `find` runs a rule's source in a context.
  @spec findings(RunnerBase.t() | nil, [Rule.t()], Context.t(), (Rule.t(), Context.t() -> result)) ::
          {%{atom() => result}, [String.t()]}
  def findings(nil, _rules, _context, _find), do: {%{}, []}

  def findings(%RunnerBase{} = base, rules, %Context{} = context, find) do
    case Enum.filter(rules, &(&1.policy == :ledger and not compiled?(&1))) do
      [] -> {%{}, []}
      rules -> ledger_findings(base, rules, context, find)
    end
  end

  defp ledger_findings(base, rules, context, find) do
    paths = cache_paths(base.commit, rules, context)

    cached =
      for rule <- rules, {:ok, findings} <- [read_cache(paths[rule.name])], into: %{} do
        {rule.name, {:ok, findings}}
      end

    {computed, cache?, notes} =
      case Enum.reject(rules, &is_map_key(cached, &1.name)) do
        [] -> {%{}, false, []}
        misses -> on_checkout(base.commit, misses, context, find)
      end

    if cache? do
      for {name, {:ok, findings}} <- computed, do: write_cache(paths[name], findings)
      prune_cache(cache_dir(context))
    end

    {Map.merge(cached, computed), notes}
  end

  defp on_checkout(commit, rules, context, find) do
    short = String.slice(commit, 0, 12)
    parent = self()
    ref = make_ref()

    result =
      Worktree.with_checkout(
        context.root,
        commit,
        fn root ->
          base_context = %{
            context
            | root: root,
              config: %{context.config | root: root},
              changed_files: nil
          }

          by_rule =
            Map.new(rules, fn rule ->
              {rule.name, on_base_side(find.(rule, base_context), short)}
            end)

          {:ok, by_rule, Worktree.unchanged?(context.root, root, commit)}
        end,
        on_cleanup_error: &send(parent, {ref, &1})
      )

    notes = cleanup_notes(ref)

    case result do
      {:ok, by_rule, true} ->
        {by_rule, true, notes}

      {:ok, by_rule, false} ->
        changed =
          "the base checkout at #{short} changed while the sources ran; its findings were not cached"

        {by_rule, false, [changed | notes]}

      {:error, message} ->
        error = {:error, "could not check out the base side at #{short}: #{message}"}
        {Map.new(rules, &{&1.name, error}), false, notes}
    end
  end

  defp on_base_side({:ok, _} = ok, _short), do: ok

  defp on_base_side({:error, message}, short),
    do: {:error, "the source failed on the base side at #{short}: #{message}"}

  defp cleanup_notes(ref) do
    receive do
      {^ref, note} -> [note | cleanup_notes(ref)]
    after
      0 -> []
    end
  end

  # The cache file of each rule, or nil when the base tree or the source version is unknown.
  defp cache_paths(commit, rules, context) do
    tree =
      case Git.tree(context.root, commit) do
        {:ok, tree} -> tree
        {:error, _} -> nil
      end

    Map.new(rules, fn rule ->
      case {tree, version(rule.source)} do
        {tree, version} when is_binary(tree) and is_integer(version) and version > 0 ->
          name = cache_name(tree, version, rule, context.config)
          {rule.name, Path.join(cache_dir(context), name)}

        _ ->
          {rule.name, nil}
      end
    end)
  end

  # The ledger's own directory under the shared `cache_dir`, so its pruning touches nothing else.
  defp cache_dir(%Context{cache_dir: dir}), do: Path.join(dir, "ledger")

  defp version(source) do
    if Code.ensure_loaded?(source) and function_exported?(source, :version, 0),
      do: source.version(),
      else: 1
  end

  # The package's own version, fixed when it is compiled (`Application.spec/2` is nil while the
  # application is not loaded).
  @package_version Mix.Project.config()[:version]

  @doc false
  # The cache file name for a rule's base findings (see the module comment).
  @spec cache_name(String.t(), pos_integer(), Rule.t(), Config.t(), term()) :: String.t()
  def cache_name(
        tree,
        version,
        %Rule{} = rule,
        %Config{} = config,
        package_version \\ @package_version
      ) do
    settings =
      config
      |> Map.from_struct()
      |> Map.drop([:root, :rules, :raw])
      |> Map.put(:deadlines, Keyword.get(config.raw, :deadlines))

    term = Rule.stable_term({package_version, rule.name, rule.digest, settings})

    digest =
      :sha256
      |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)

    "#{tree}-#{version}-#{digest}.etf"
  end

  @cache_max_age_seconds 30 * 86_400

  # Cache files (and temporary files a crashed write left) older than 30 days are deleted, so the cache
  # does not grow without bound as base trees change. Failures are ignored, like a failed cache write.
  defp prune_cache(dir) do
    cutoff = System.os_time(:second) - @cache_max_age_seconds

    with {:ok, names} <- File.ls(dir) do
      for name <- names, Path.extname(name) in [".etf", ".tmp"], path = Path.join(dir, name) do
        case File.stat(path, time: :posix) do
          {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < cutoff -> File.rm(path)
          _ -> :ok
        end
      end
    end

    :ok
  end

  # A cache file that is missing, unreadable or not a list of findings is a miss (and is rewritten).
  defp read_cache(nil), do: :miss

  defp read_cache(path) do
    with {:ok, binary} <- File.read(path),
         findings when is_list(findings) <- decode(binary),
         true <- findings?(findings) do
      {:ok, findings}
    else
      _ -> :miss
    end
  end

  @finding_keys Finding.__struct__() |> Map.keys() |> Enum.sort()

  # A proper list of `%Finding{}` structs with exactly the struct's keys.
  defp findings?([]), do: true

  defp findings?([%Finding{} = finding | rest]),
    do: Enum.sort(Map.keys(finding)) == @finding_keys and findings?(rest)

  defp findings?(_), do: false

  # Not `:safe`: a finding's scope holds the project's module and function atoms, which a fresh VM
  # (each `mix debt_ceiling` run) has not loaded, and a module deleted on HEAD never will be; `:safe`
  # would refuse every such file. The cache is written only by this package under `_build/`, so it is
  # trusted as `.beam` files there are; its shape is still checked, and anything else is a miss.
  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :corrupt
  end

  # Written through a temporary file and a rename, so a reader never sees half a file. A cache that
  # cannot be written is not an error: the next run computes the findings again.
  defp write_cache(nil, _findings), do: :ok

  defp write_cache(path, findings) do
    tmp =
      Path.join(
        Path.dirname(path),
        ".#{Path.basename(path)}.#{System.unique_integer([:positive])}.tmp"
      )

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, :erlang.term_to_binary(findings)),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      _ ->
        _ = File.rm(tmp)
        :ok
    end
  end
end
