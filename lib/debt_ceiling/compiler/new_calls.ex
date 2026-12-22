defmodule DebtCeiling.Compiler.NewCalls do
  @moduledoc false
  # Compares the call sites of tagged code with the baseline: which calls are new, and what they do to
  # their callee's ceiling.

  alias DebtCeiling.{Baseline, Join}
  alias DebtCeiling.Tags.Tag

  @typedoc """
  Calls above their baseline row: `sites` are the ones too many, all with one key, and `ceiling` is the
  callee's committed total.
  """
  @type new :: %{
          tag: Tag.t(),
          sites: [Join.site(), ...],
          ceiling: pos_integer(),
          verdict: verdict()
        }

  @typedoc """
  What the new calls do to the ceiling:

    * `{:rises, total}`: the callee's total is above it;
    * `{:rises_at_least, total}`: so it is even without the calls of files about to be compiled again;
    * `:holds`: the total is not above it, as the calls moved: as many went away elsewhere;
    * `{:undecided, files}`: it depends on these files, which changed since their calls were recorded;
    * `{:unknown, files}`: it seems to hold, but not every call in these files is recorded.
  """
  @type verdict ::
          {:rises | :rises_at_least, pos_integer()}
          | :holds
          | {:undecided | :unknown, [String.t(), ...]}

  @typedoc """
  What is not known of the project's calls: the call sites of the files that `changed` since they were
  recorded, the files that are `unrecorded` as they have not been compiled yet, and those with calls
  that were not recorded and will not be (`unsure`).
  """
  @type gaps :: %{changed: [Join.site()], unrecorded: [String.t()], unsure: [String.t()]}

  @typedoc """
  A callee's total: at `least` this, `more` calls if the files in `changed` keep theirs.
  """
  @type total :: %{
          least: pos_integer(),
          more: non_neg_integer(),
          changed: [String.t()],
          unsure: [String.t()]
        }

  @doc false
  # Splits `sites` into:
  #
  #   * `new`: the calls above their row, one entry for each key;
  #   * `known`: the calls their row covers;
  #   * `unset`: the calls of tags that have no ceiling yet. Nothing is new there: the first run of the
  #     rule makes their number the ceiling.
  #
  # `totals` is called with the callees of new calls, only when there are any, and returns the total of
  # each (`totals/4`).
  @spec judge([Join.site()], Baseline.t() | :missing, ([String.t()] -> %{String.t() => total()})) ::
          %{new: [new()], known: [Join.site()], unset: [Join.site()]}
  def judge(sites, committed, totals) do
    rows = if committed == :missing, do: %{}, else: committed.rows
    ceilings = if committed == :missing, do: %{}, else: Join.ceilings(committed)
    {set, unset} = Enum.split_with(sites, &Map.has_key?(ceilings, callee(&1)))

    # With more calls than the row has, which of them is new is not known: the last ones are taken.
    {known, new} =
      set
      |> Enum.group_by(&Join.site_key/1)
      |> Enum.map(fn {key, sites} -> Enum.split(sites, Map.get(rows, key, 0)) end)
      |> Enum.unzip()

    new = new |> Enum.reject(&(&1 == [])) |> Enum.sort_by(&{hd(&1).file, hd(&1).line})
    callees = new |> Enum.map(&callee(hd(&1))) |> Enum.uniq()
    totals = if callees == [], do: %{}, else: totals.(callees)

    new =
      for [%{callee_tag: tag} = site | _] = sites <- new do
        ceiling = Map.fetch!(ceilings, callee(site))
        total = Map.fetch!(totals, callee(site))
        %{tag: tag, sites: sites, ceiling: ceiling, verdict: verdict(ceiling, total)}
      end

    %{new: new, known: Enum.concat(known), unset: unset}
  end

  defp verdict(ceiling, %{least: least, more: more} = total) do
    cond do
      least > ceiling and more == 0 -> {:rises, least}
      least > ceiling -> {:rises_at_least, least}
      least + more > ceiling -> {:undecided, total.changed}
      total.unsure != [] -> {:unknown, total.unsure}
      true -> :holds
    end
  end

  @doc false
  # Whether the calls certainly raise their callee's total above its ceiling.
  @spec rise?(new()) :: boolean()
  def rise?(%{verdict: {kind, _total}}), do: kind in [:rises, :rises_at_least]
  def rise?(%{verdict: :holds}), do: false

  @doc false
  # Each callee's total over the project: its tag's row and its call sites in `sites`. The committed
  # rows stand in for the unrecorded files: in an umbrella, an app's compiler runs before the apps that
  # depend on it are compiled.
  @spec totals([String.t()], [Join.site()], Baseline.t(), gaps()) :: %{String.t() => total()}
  def totals(callees, sites, %Baseline{rows: rows}, gaps) do
    counted = Enum.frequencies_by(sites, &callee/1)
    changed = Enum.group_by(gaps.changed, &callee/1, & &1.file)
    unrecorded = MapSet.new(gaps.unrecorded)

    assumed =
      for {[file, _caller, callee] = key, count} <- rows,
          file in unrecorded and not Join.tag_key?(key),
          reduce: %{} do
        assumed -> Map.update(assumed, callee, count, &(&1 + count))
      end

    Map.new(callees, fn callee ->
      files = Map.get(changed, callee, [])

      {callee,
       %{
         least: 1 + Map.get(counted, callee, 0) + Map.get(assumed, callee, 0),
         more: length(files),
         changed: files |> Enum.uniq() |> Enum.sort(),
         unsure: Enum.sort(gaps.unsure)
       }}
    end)
  end

  defp callee(%{callee_tag: tag}), do: Join.callee_name(tag.target)
end
