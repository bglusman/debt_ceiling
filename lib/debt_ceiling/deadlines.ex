defmodule DebtCeiling.Deadlines do
  @moduledoc false
  # What a tag's `until:` does. A deadline is missed from the day after its date, by the date in UTC, so
  # that every machine and time zone agrees with CI. Only calls can miss one: a tag without calls is
  # paid off.
  #
  # The `:debt_tags` source marks the calls (`data/3`). From the marks the runner makes the report's
  # overdue debt (`overdue/1`), and fails the rule where that was asked for (`judge/3`).

  alias DebtCeiling.{Config, Finding, Outcome, Report}
  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.Tags.Tag

  @doc false
  # The days since the tag's date; nil when it has none, or it is not missed.
  @spec days_overdue(Tag.t(), Date.t()) :: pos_integer() | nil
  def days_overdue(%Tag{until: nil}, _today), do: nil

  def days_overdue(%Tag{until: until}, today) do
    days = Date.diff(today, until)
    if days > 0, do: days
  end

  @doc false
  # What a missed deadline of the tag does. The tag's own setting wins over the config's.
  @spec on_due(Tag.t(), Config.t()) :: :warn | :fail
  def on_due(%Tag{on_due: nil}, config), do: Keyword.fetch!(config.deadlines, :on_due)
  def on_due(%Tag{on_due: on_due}, _config), do: on_due

  @doc false
  # The `data` of a finding for a call of tagged code: `overdue:` when the tag's deadline is missed, and
  # `invalid_deadline:` when what the tag says about its deadline is wrong.
  @spec data(Tag.t(), Config.t(), Date.t()) :: map()
  def data(tag, config, today) do
    on_due = on_due(tag, config)
    days = days_overdue(tag, today)

    overdue =
      if days,
        do: %{overdue: %{until: tag.until, days: days, reason: tag.reason, on_due: on_due}},
        else: %{}

    if tag.deadline_problems == [],
      do: overdue,
      else:
        Map.put(overdue, :invalid_deadline, %{problems: tag.deadline_problems, on_due: on_due})
  end

  @doc false
  # The overdue tags of the calls that each debt rule counted, those that fail the run first, then the
  # oldest. A call that more than one rule counts is one call.
  @spec overdue([[Finding.t()]]) :: [Report.overdue()]
  def overdue(calls_by_rule) do
    calls_by_rule
    |> Enum.map(fn calls ->
      for(%{data: %{overdue: overdue}, key: key} <- calls, do: {key, overdue})
      |> Enum.frequencies()
    end)
    |> Enum.reduce(%{}, &Map.merge(&1, &2, fn _call, a, b -> max(a, b) end))
    |> Enum.group_by(fn {{[_file, _caller, callee], _overdue}, _count} -> callee end)
    |> Enum.map(fn {callee, [{{_key, overdue}, _count} | _] = calls} ->
      Map.merge(overdue, %{
        tag: callee,
        call_sites: Enum.sum(for {_call, count} <- calls, do: count),
        files: for({{[file | _], _overdue}, _count} <- calls, uniq: true, do: file) |> Enum.sort()
      })
    end)
    |> Enum.sort_by(&{&1.on_due != :fail, -&1.days, &1.tag})
  end

  @doc false
  # Fails the outcome of the rule that counted `calls` when one is of an overdue tag with
  # `on_due: :fail`, whatever the rule's tier: who sets that asks for the failure. A deadline that is not
  # valid is never a pass, and fails in the same case.
  #
  # An update records what is counted and can settle no deadline, so there it is only for review.
  @spec judge(Outcome.t(), [Finding.t()], :local | :check | :update) :: Outcome.t()
  def judge(%Outcome{} = outcome, calls, mode) do
    late =
      for %{data: %{overdue: %{on_due: :fail}}, key: [_, _, callee]} <- calls,
          uniq: true,
          do: callee

    invalid = for %{data: %{invalid_deadline: %{on_due: on_due}}} <- calls, uniq: true, do: on_due

    status =
      cond do
        late != [] or :fail in invalid -> if mode == :update, do: :review, else: :fail
        invalid != [] -> :review
        true -> :pass
      end

    notes = for callee <- Enum.sort(late), do: "#{callee} is overdue (on_due: :fail)"
    %{outcome | status: Tier.worst(outcome.status, status), notes: outcome.notes ++ notes}
  end
end
