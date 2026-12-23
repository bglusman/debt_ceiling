defmodule DebtCeiling.Join do
  @moduledoc false
  # Joins the recorded calls (`DebtCeiling.Calls`) with the debt tags (`DebtCeiling.Tags`): which call
  # sites are calls of tagged code, and which baseline row each one counts in.
  #
  # The compiler and the `:debt_tags` source both take tags, call sites and keys from here, so a call
  # the compiler calls new is one the source counts.
  #
  # A debt rule's baseline key has three columns: the file, the caller and the tagged callee, which is
  # also the group each ceiling is for (`group_column/0`). Each tag has a row of its own as well, with
  # `(tag)` in the caller's column and the count 0, so a tag nobody calls still has a ceiling, and its
  # first call is a rise.

  alias DebtCeiling.{Baseline, Calls, Tags}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Tags.Tag

  @typedoc "The tags by what they match: a module, or a function at each arity it accepts."
  @type tags :: %{Tag.target() => Tag.t()}

  @typedoc """
  One call of tagged code. `file` is the compiled file the call counts in and `at` the place it is
  written, when that is another one (see `DebtCeiling.Calls`).
  """
  @type site :: %{
          caller: Calls.caller(),
          callee_tag: Tag.t(),
          file: String.t(),
          line: non_neg_integer(),
          at: {String.t(), non_neg_integer()} | nil,
          via_macro: boolean()
        }

  @tag_caller "(tag)"
  @outside_root "(outside the project)"
  @group_column 2

  @doc false
  # The tags in force, those read from docs (`DebtCeiling.Tags.index/2`) and those of the config, at
  # every arity their functions accept. For a module or function tagged by both, the config's wins, as
  # the project wrote it on purpose for code that may not be its own.
  #
  # A config tag on any accepted arity is a tag of the whole function, so two of them may turn out to be
  # one function: an error, as is the same target given twice. A function that is not in the docs is
  # taken as written.
  @spec tags(Tags.index(), [Tag.t()]) :: {:ok, tags()} | {:error, String.t()}
  def tags(%{tags: doc_tags, optional: optional}, config_tags) do
    with {:ok, config_tags} <- whole_functions(config_tags, optional) do
      {:ok, Map.merge(at_every_arity(Map.values(doc_tags)), at_every_arity(config_tags))}
    end
  end

  # `config_tags` are in the order of the config's entries.
  defp whole_functions(config_tags, optional) do
    config_tags
    |> Enum.with_index()
    |> Enum.reduce_while({[], %{}}, fn {written, index}, {tags, seen} ->
      %{target: target} = tag = whole_function(written, optional)
      name = "debt_tags[#{index}] (#{callee_name(written.target)})"

      case seen do
        %{^target => other} ->
          {:halt,
           {:error,
            "#{name} and #{other} tag the same function: #{callee_name(target)} has default " <>
              "arguments"}}

        _ ->
          {:cont, {[tag | tags], Map.put(seen, target, name)}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {tags, _seen} -> {:ok, tags}
    end
  end

  defp whole_function(%Tag{target: target} = tag, optional) do
    case {target, optional[target]} do
      {{module, fun, _arity}, _first..last//_ = arities} ->
        %{tag | target: {module, fun, last}, arities: arities}

      _ ->
        tag
    end
  end

  @doc false
  # The tags by what they match (`tags/2`).
  @spec at_every_arity([Tag.t()]) :: tags()
  def at_every_arity(tags) do
    for tag <- tags, target <- accepted(tag), into: %{}, do: {target, tag}
  end

  defp accepted(%Tag{target: {module, fun, _arity}, arities: %Range{} = arities}),
    do: Enum.map(arities, &{module, fun, &1})

  defp accepted(%Tag{target: target}), do: [target]

  @doc false
  # The calls of tagged code in `records`, by file and line.
  #
  # A function's tag matches its calls (as a macro too); a module's tag matches every call into the
  # module, its struct and its `import`. A call of a tagged function in a tagged module is a call site
  # of both tags, each with its own ceiling. Calls from the tagged module itself are left out; those
  # from a module nested in it are not. `count_macro_generated: false` drops the calls marked
  # `via_macro`.
  @spec call_sites([Calls.t()], tags(), keyword()) :: [site()]
  def call_sites(records, tags, opts \\ []) do
    generated? = Keyword.get(opts, :count_macro_generated, true)

    sites =
      for %{file: file, calls: calls} <- records,
          %{caller: caller, callee: callee} = call <- calls,
          generated? or not call.via_macro,
          elem(caller, 0) != elem(callee, 0),
          target <- targets(callee),
          tag = tags[target] do
        %{
          caller: caller,
          callee_tag: tag,
          file: file,
          line: call.line,
          at: Map.get(call, :at),
          via_macro: call.via_macro
        }
      end

    Enum.sort_by(sites, &{&1.file, &1.line})
  end

  @doc false
  # Of the outlines (by file), the records of the files that call tagged code, which are all that
  # `call_sites/3` needs, and the files whose calls cannot be read.
  @spec calling(%{String.t() => Calls.outline()}, tags()) ::
          {%{String.t() => Calls.t()}, [String.t()]}
  def calling(outlines, tags) do
    tagged? = fn callee -> Enum.any?(targets(callee), &is_map_key(tags, &1)) end

    for {file, outline} <- outlines,
        Enum.any?(Calls.callees(outline), tagged?),
        reduce: {%{}, []} do
      {records, unreadable} ->
        case Calls.expand(outline) do
          {:ok, record} -> {Map.put(records, file, record), unreadable}
          :invalid -> {records, [file | unreadable]}
        end
    end
  end

  defp targets({module, _fun, _arity} = mfa), do: [mfa, module]
  defp targets({module, _use}), do: [module]

  @doc false
  # The key column that holds the callee, for the ceiling policy's `group_by:`.
  @spec group_column() :: non_neg_integer()
  def group_column, do: @group_column

  @doc false
  # A call site's baseline key: `[file, caller, callee]`.
  @spec site_key(site()) :: [String.t()]
  def site_key(%{file: file, caller: caller, callee_tag: tag}),
    do: [file, caller_name(caller), callee_name(tag.target)]

  @doc false
  # The baseline key of the tag's own row: `[file, "(tag)", callee]`.
  @spec tag_key(Tag.t(), Path.t()) :: [String.t()]
  def tag_key(%Tag{} = tag, root),
    do: [tag_file(tag, root) || @outside_root, @tag_caller, callee_name(tag.target)]

  @doc false
  # Whether a baseline key is a tag's own row, not a call site's.
  @spec tag_key?([String.t()]) :: boolean()
  def tag_key?(key), do: match?([_file, @tag_caller, _callee], key)

  @doc false
  # The file a tag is declared in, relative to `root`; nil when it is unknown or outside `root` (a
  # dependency kept elsewhere), where its path would differ between machines.
  @spec tag_file(Tag.t(), Path.t()) :: String.t() | nil
  def tag_file(%Tag{source: :config, file: file}, _root), do: file
  def tag_file(%Tag{file: nil}, _root), do: nil

  def tag_file(%Tag{file: file}, root) do
    case Paths.relative(file, root) do
      {:ok, rel} -> rel
      :error -> nil
    end
  end

  @doc false
  # Where a tag is, to follow its name: ` (lib/pricing.ex:12)`, or nothing when that is unknown.
  @spec tag_place(Tag.t(), Path.t()) :: String.t()
  def tag_place(%Tag{line: line} = tag, root) do
    case tag_file(tag, root) || tag.file do
      nil -> ""
      file when line == nil -> " (#{file})"
      file -> " (#{file}:#{line})"
    end
  end

  @doc false
  # `MyApp.Pricing.compute/2`, or `MyApp.Pricing` for a module tag.
  @spec callee_name(Tag.target()) :: String.t()
  def callee_name({module, fun, arity}), do: Exception.format_mfa(module, fun, arity)
  def callee_name(module), do: inspect(module)

  @doc false
  # `MyApp.Orders.total/1`, or `MyApp.Orders (body)` for code in the module's body.
  @spec caller_name(Calls.caller()) :: String.t()
  def caller_name({module, :body}), do: "#{inspect(module)} (body)"
  def caller_name({module, fun, arity}), do: Exception.format_mfa(module, fun, arity)

  @doc false
  # Each callee's committed total: its calls, and 0 for a tag's own row, whatever that says. A callee
  # without a row has no ceiling yet; one with only its tag's row has the ceiling 0.
  @spec ceilings(Baseline.t()) :: %{String.t() => non_neg_integer()}
  def ceilings(%Baseline{} = baseline) do
    %Baseline{rows: rows} = zero_tags(baseline)

    for {[_file, _caller, callee], count} <- rows, reduce: %{} do
      totals -> Map.update(totals, callee, count, &(&1 + count))
    end
  end

  @doc false
  # The baseline with the count of each tag's own row set to 0. A baseline written by alpha.1 has 1
  # there, which would hide the first new call of the tag in a total that is one too high.
  @spec zero_tags(Baseline.t()) :: Baseline.t()
  def zero_tags(%Baseline{rows: rows} = baseline) do
    zeroed = Map.new(rows, fn {key, count} -> {key, if(tag_key?(key), do: 0, else: count)} end)
    %{baseline | rows: zeroed}
  end

  @doc false
  # Whether a baseline has a tag row that is not 0: one that alpha.1 wrote.
  @spec old_tag_rows?(Baseline.t()) :: boolean()
  def old_tag_rows?(%Baseline{rows: rows}),
    do: Enum.any?(rows, fn {key, count} -> tag_key?(key) and count != 0 end)
end
