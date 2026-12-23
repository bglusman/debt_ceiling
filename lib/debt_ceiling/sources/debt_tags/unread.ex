defmodule DebtCeiling.Sources.DebtTags.Unread do
  @moduledoc false
  # What a count cannot know of packages compiled without docs: whether they have debt tags, and whether a
  # function that the config tags at one arity is the same one at another (default arguments).

  alias DebtCeiling.{Baseline, Context, Join}
  alias DebtCeiling.Runner.Once
  alias DebtCeiling.Sources.DebtTags.Project
  alias DebtCeiling.Tags.Tag

  @doc false
  # The notes about it. It is an error when a ceiling would fall while calls at another arity, which may
  # have been part of it, are not counted: the baseline would be lowered, and new calls of them unseen.
  @spec check(Context.t(), Project.t(), [Join.site()], keyword()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def check(%Context{} = ctx, %{other_arities: []} = read, _sites, _opts),
    do: {:ok, packages(ctx, read)}

  def check(%Context{} = ctx, read, sites, opts) do
    counted = counted(sites)
    ceilings = ceilings(ctx)

    # All of them in one pass over the project's calls.
    others = for {_target, others, _package} <- read.other_arities, other <- others, do: other
    tags = Map.new(others, &{&1, %Tag{target: &1}})
    uncounted = read.records |> Join.call_sites(tags, opts) |> counted()

    read.other_arities
    |> Enum.map(fn {target, others, package} ->
      calls = Enum.sum(for other <- others, do: Map.get(uncounted, other, 0))
      falls = if calls > 0, do: falls([target | others], target, counted, ceilings), else: []
      {falls, target, others, package, calls}
    end)
    |> Enum.split_with(&match?({[_ | _], _, _, _, _}, &1))
    |> case do
      {[], known} -> {:ok, Enum.map(known, &note/1) ++ packages(ctx, read)}
      {falling, _known} -> {:error, Enum.map_join(falling, " ", &error/1)}
    end
  end

  defp counted(sites), do: Enum.frequencies_by(sites, & &1.callee_tag.target)

  defp ceilings(ctx) do
    case Baseline.read(ctx.root, ctx.rule.name) do
      {:ok, baseline} -> Join.ceilings(baseline)
      _ -> %{}
    end
  end

  # The config's tag has a row of its own.
  defp falls(targets, tagged, counted, ceilings) do
    for target <- targets,
        name = Join.callee_name(target),
        before = ceilings[name],
        now = Map.get(counted, target, 0) + if(target == tagged, do: 1, else: 0),
        before > now,
        do: "#{name} would fall from #{before} to #{now}"
  end

  defp error({falls, _target, others, package, calls}) do
    calls =
      if calls == 1,
        do: "1 call of #{names(others)} is",
        else: "#{calls} calls of #{names(others)} are"

    "debt_tags: #{calls} not counted, and #{Enum.join(falls, " and ")}. Without docs in #{package} it is not " <>
      "known whether they are one function: tag #{names(others)} in debt_tags: too."
  end

  defp note({[], target, others, package, _calls}) do
    "debt_tags: #{Join.callee_name(target)} is tagged, but its module also has #{names(others)}, and " <>
      "without docs in #{package} it is not known whether they are one function. Calls of " <>
      "#{names(others)} are not counted: tag #{if match?([_], others), do: "it", else: "them"} too if " <>
      "they should be."
  end

  defp names(targets), do: Enum.map_join(targets, " and ", &Join.callee_name/1)

  # Of the packages that are called, but for calls that the config tags. The first rule of a run says it.
  defp packages(_ctx, %{unread: []}), do: []

  defp packages(%{config: config, rule: rule, once: once}, read) do
    unread = Map.new(read.unread)
    tagged = Join.at_every_arity(config.debt_tags)

    packages =
      for %{calls: calls} <- read.records,
          %{callee: callee} <- calls,
          package = unread[elem(callee, 0)],
          not is_map_key(tagged, callee) and not is_map_key(tagged, elem(callee, 0)),
          uniq: true,
          do: package

    for package <- Enum.sort(packages),
        Once.run(once, {__MODULE__, package}, fn -> rule.name end) == rule.name,
        do: "#{package} was compiled without docs; debt tags in it cannot be read"
  end
end
