defmodule DebtCeiling.Compiler.NewCalls do
  @moduledoc false
  # Compares the call sites of tagged code with the baseline: which calls are new, and what they do to
  # their callee's ceiling.

  alias DebtCeiling.{Baseline, Join}
  alias DebtCeiling.Tags.Tag

  @typedoc """
  Calls above their baseline row: `sites` are the ones too many, all with one key. `ceiling` is the
  callee's committed total and `total` what it is now. A `total` that is not above the `ceiling` means
  that the calls moved: as many went away elsewhere.
  """
  @type new :: %{
          tag: Tag.t(),
          sites: [Join.site(), ...],
          ceiling: pos_integer(),
          total: non_neg_integer()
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
  @spec judge([Join.site()], Baseline.t() | :missing, ([String.t()] -> %{String.t() => integer()})) ::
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
        %{
          tag: tag,
          sites: sites,
          ceiling: Map.fetch!(ceilings, callee(site)),
          total: Map.fetch!(totals, callee(site))
        }
      end

    %{new: new, known: Enum.concat(known), unset: unset}
  end

  @doc false
  # Whether the calls raise their callee's total above its ceiling.
  @spec rise?(new()) :: boolean()
  def rise?(%{ceiling: ceiling, total: total}), do: total > ceiling

  @doc false
  # Each callee's total over the project: its tag's row and its call sites in `sites`. The committed
  # rows stand in for the files in `unrecorded`, which have not been compiled yet (in an umbrella, an
  # app's compiler runs before the apps that depend on it are compiled).
  @spec totals([String.t()], [Join.site()], Baseline.t(), [String.t()]) ::
          %{String.t() => pos_integer()}
  def totals(callees, sites, %Baseline{rows: rows}, unrecorded) do
    counted = Enum.frequencies_by(sites, &callee/1)
    unrecorded = MapSet.new(unrecorded)

    assumed =
      for {[file, _caller, callee] = key, count} <- rows,
          file in unrecorded and not Join.tag_key?(key),
          reduce: %{} do
        assumed -> Map.update(assumed, callee, count, &(&1 + count))
      end

    Map.new(callees, &{&1, 1 + Map.get(counted, &1, 0) + Map.get(assumed, &1, 0)})
  end

  defp callee(%{callee_tag: tag}), do: Join.callee_name(tag.target)
end
