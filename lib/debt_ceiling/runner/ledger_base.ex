defmodule DebtCeiling.Runner.LedgerBase do
  @moduledoc false
  # The base side of ledger rules (spec 6.2, "Ledger"): each rule's source is run on a temporary
  # checkout of the base commit with HEAD's rule and config; only the root changes. The base side sees
  # the whole project (`changed_files: nil`); a rule's `scope: :changed` is applied to both sides by the
  # ledger policy, so the base findings depend only on the base tree and the rule and can be cached.
  #
  # Findings are cached as ETF at `_build/debt_ceiling/cache/<tree>-<version>-<digest>.etf`: the base
  # commit's tree, the source's `version/0` (1 without one) and a digest of the rule's name and
  # definition (`Rule.digest`, which leaves out the name that findings carry) and the config's top-level
  # `paths` and `exclude` (which select the rule's files). One checkout serves every rule that
  # misses the cache, and none is made when every rule hits.

  alias DebtCeiling.{Context, Finding, Git, Rule, Worktree}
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
    rules = Enum.filter(rules, &(&1.policy == :ledger and not compiled?(&1)))
    paths = cache_paths(base.commit, rules, context)

    cached =
      for rule <- rules, {:ok, findings} <- [read_cache(paths[rule.name])], into: %{} do
        {rule.name, {:ok, findings}}
      end

    {computed, notes} =
      case Enum.reject(rules, &is_map_key(cached, &1.name)) do
        [] -> {%{}, []}
        misses -> on_checkout(base.commit, misses, context, find)
      end

    for {name, {:ok, findings}} <- computed, do: write_cache(paths[name], findings)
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

          {:ok,
           Map.new(rules, fn rule ->
             {rule.name, on_base_side(find.(rule, base_context), short)}
           end)}
        end,
        on_cleanup_error: &send(parent, {ref, &1})
      )

    notes = cleanup_notes(ref)

    case result do
      {:ok, by_rule} ->
        {by_rule, notes}

      {:error, message} ->
        error = {:error, "could not check out the base side at #{short}: #{message}"}
        {Map.new(rules, &{&1.name, error}), notes}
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
          {rule.name,
           Path.join(context.cache_dir, "#{tree}-#{version}-#{digest(rule, context)}.etf")}

        _ ->
          {rule.name, nil}
      end
    end)
  end

  defp version(source) do
    if function_exported?(source, :version, 0), do: source.version(), else: 1
  end

  defp digest(rule, %Context{config: config}) do
    term = {rule.name, rule.digest, config.paths, config.exclude}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  # A cache file that is missing, unreadable or not a list of findings is a miss (and is rewritten).
  defp read_cache(nil), do: :miss

  defp read_cache(path) do
    with {:ok, binary} <- File.read(path),
         findings when is_list(findings) <- decode(binary),
         true <- Enum.all?(findings, &is_struct(&1, Finding)) do
      {:ok, findings}
    else
      _ -> :miss
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary, [:safe])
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
