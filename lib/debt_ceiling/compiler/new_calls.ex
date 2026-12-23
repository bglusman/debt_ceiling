defmodule DebtCeiling.Compiler.NewCalls do
  @moduledoc false
  # Compares the call sites of tagged code with the baseline: which calls are new, and what they do to
  # their callee's ceiling.

  alias DebtCeiling.{Baseline, Join}
  alias DebtCeiling.Tags.Tag

  @typedoc """
  Calls above their baseline row: `sites` are the ones too many, all with one key, `ceiling` is the
  callee's committed total, and `assumed` is how many calls of the total its verdict is about are
  baseline rows of files that no app compiles in this environment.
  """
  @type new :: %{
          tag: Tag.t(),
          sites: [Join.site(), ...],
          ceiling: pos_integer(),
          assumed: non_neg_integer(),
          verdict: verdict()
        }

  @typedoc """
  What the new calls do to the ceiling. The first three are final, as no app compiled later can change
  them (`final?/1`):

    * `{:rises, total}`: the callee's total is above it;
    * `{:rises_at_least, total}`: so it is even without the calls of files not compiled yet;
    * `:holds`: the total is not above it, as the calls moved: as many went away elsewhere;
    * `{:undecided, names}`: it depends on these files (or apps), which are not compiled yet;
    * `{:unknown, files}`: it seems to hold, but not every call in these files is recorded.
  """
  @type verdict ::
          {:rises | :rises_at_least, pos_integer()}
          | :holds
          | {:undecided | :unknown, [String.t(), ...]}

  @typedoc """
  What is known of the whole project's calls: the call `sites` in the files with a current record, the
  files still `waiting` to be compiled, those without one that no app compiles in this environment
  (`uncompiled`), the compiled files with calls that were not recorded (`unsure`), and the callees whose
  tag may be gone, each with what has to compile first (`late`).
  """
  @type project :: %{
          sites: [Join.site()],
          waiting: [String.t()],
          uncompiled: [String.t()],
          unsure: [String.t()],
          late: %{String.t() => String.t()}
        }

  @doc false
  # Splits `sites` into:
  #
  #   * `new`: the calls above their row, one entry for each key;
  #   * `known`: the calls their row covers;
  #   * `unset`: the calls of tags that have no ceiling yet. Nothing is new there: the first run of the
  #     rule makes their number the ceiling.
  #
  # `project` is called with the tags of the new calls, only when there are any.
  @spec judge([Join.site()], Baseline.t() | :missing, ([Tag.t(), ...] -> project())) ::
          %{new: [new()], known: [Join.site()], unset: [Join.site()]}
  def judge(sites, committed, project) do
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
    new = if new == [], do: [], else: verdicts(new, rows, ceilings, project)
    %{new: new, known: Enum.concat(known), unset: unset}
  end

  defp verdicts(new, rows, ceilings, project) do
    project = project.(new |> Enum.map(&hd(&1).callee_tag) |> Enum.uniq())
    counted = Enum.frequencies_by(project.sites, &callee/1)
    uncompiled = MapSet.new(project.uncompiled)

    for [%{callee_tag: tag} = site | _] = sites <- new do
      callee = callee(site)
      ceiling = Map.fetch!(ceilings, callee)

      assumed =
        Enum.sum(
          for {[file, _caller, ^callee] = key, count} <- rows,
              file in uncompiled and not Join.tag_key?(key),
              do: count
        )

      # The tag's own row counts too.
      total = 1 + Map.get(counted, callee, 0) + assumed
      verdict = verdict(ceiling, total, project.late[callee], project)
      %{tag: tag, sites: sites, ceiling: ceiling, assumed: assumed, verdict: verdict}
    end
  end

  defp verdict(_ceiling, _total, late, _project) when late != nil, do: {:undecided, [late]}

  defp verdict(ceiling, total, nil, %{waiting: waiting, unsure: unsure}) do
    cond do
      total > ceiling and waiting == [] -> {:rises, total}
      total > ceiling -> {:rises_at_least, total}
      waiting != [] -> {:undecided, Enum.sort(waiting)}
      unsure != [] -> {:unknown, Enum.sort(unsure)}
      true -> :holds
    end
  end

  @doc false
  @spec final?(new()) :: boolean()
  def final?(%{verdict: verdict}),
    do: not match?({kind, _files} when kind in [:undecided, :unknown], verdict)

  @doc false
  # Whether the calls certainly raise their callee's total above its ceiling.
  @spec rise?(new()) :: boolean()
  def rise?(%{verdict: verdict}),
    do: match?({kind, _total} when kind in [:rises, :rises_at_least], verdict)

  defp callee(%{callee_tag: tag}), do: Join.callee_name(tag.target)
end
