defmodule DebtCeiling.Deadlines do
  @moduledoc false
  # What a tag's `until:` does. A deadline is missed from the day after its date, by the date in UTC, so
  # that every machine and time zone agrees with CI. Only calls can miss one: a tag without calls is
  # paid off. A dependency's own tag has no deadline here: its author does not decide when this project
  # fails.
  #
  # The `:debt_tags` source marks its findings (`tag_data/3` and `call_data/2`). From the marks the runner
  # makes the report's overdue debt (`overdue/1`), and fails the rule where that was asked for (`judge/3`).

  alias DebtCeiling.{Config, Finding, Outcome, Report}
  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.Tags.Tag

  @doc false
  # The days since the tag's date; nil when it has none, or it is not missed.
  @spec days_overdue(Tag.t(), Date.t()) :: pos_integer() | nil
  def days_overdue(%Tag{until: nil}, _today), do: nil
  def days_overdue(%Tag{dependency?: true}, _today), do: nil

  def days_overdue(%Tag{until: until}, today) do
    days = Date.diff(today, until)
    if days > 0, do: days
  end

  @doc false
  # The problems of a tag whose deadline cannot be told from what it says.
  @spec problems(Tag.t()) :: [String.t()]
  def problems(%Tag{dependency?: true}), do: []
  def problems(%Tag{deadline_problems: []}), do: []
  def problems(%Tag{problems: problems}), do: problems

  @doc false
  # What a missed deadline of the tag does. The tag's own setting wins over the config's.
  @spec on_due(Tag.t(), Config.t()) :: :warn | :fail
  def on_due(%Tag{on_due: nil}, config), do: Keyword.fetch!(config.deadlines, :on_due)
  def on_due(%Tag{on_due: on_due}, _config), do: on_due

  @doc false
  # The deadline part of the `data` of a tag's finding: `overdue` (a boolean) and `deadline`: what is
  # known of it when `overdue` is true, else nil; `invalid_deadline:` when the tag has `problems/1`. Tags without
  # calls are not overdue: only calls miss a deadline.
  @spec tag_data(Tag.t(), Config.t(), Date.t()) :: map()
  def tag_data(tag, config, today) do
    on_due = on_due(tag, config)

    overdue =
      if days = days_overdue(tag, today) do
        %{
          overdue: true,
          deadline: %{
            until: tag.until,
            days: days,
            reason: tag.reason,
            on_due: on_due,
            set_in: set_in(tag, config)
          }
        }
      else
        %{overdue: false, deadline: nil}
      end

    case problems(tag) do
      [] -> overdue
      problems -> Map.put(overdue, :invalid_deadline, %{problems: problems, on_due: on_due})
    end
  end

  # Where `on_due/2` is from: `:default` when neither the tag nor the config says.
  defp set_in(tag, config) do
    cond do
      tag.on_due != nil -> :tag
      Keyword.has_key?(config.raw[:deadlines] || [], :on_due) -> :deadlines
      true -> :default
    end
  end

  @doc false
  # The `data` of the finding of a call.
  @spec call_data(Tag.t(), Date.t()) :: map()
  def call_data(tag, today), do: %{overdue: days_overdue(tag, today) != nil}

  @doc false
  # The overdue tags in the findings of each debt rule, those that fail the run first, then the oldest. A
  # call that more than one rule counts is one call.
  @spec overdue([[Finding.t()]]) :: [Report.overdue()]
  def overdue(findings_by_rule) do
    calls =
      findings_by_rule
      |> Enum.map(fn findings ->
        Enum.frequencies(
          for %{kind: :debt_call, data: %{overdue: true}, key: key} <- findings, do: key
        )
      end)
      |> Enum.reduce(%{}, &Map.merge(&1, &2, fn _key, a, b -> max(a, b) end))
      |> Enum.group_by(fn {[_file, _caller, callee], _count} -> callee end)

    tags = for findings <- findings_by_rule, tag <- overdue_tags(findings), into: %{}, do: tag

    tags
    |> Enum.map(fn {name, {tag, overdue}} ->
      overdue
      |> Map.delete(:set_in)
      |> Map.merge(%{
        instead: tag.data[:instead],
        tag: name,
        tag_file: tag.file,
        tag_line: tag.line,
        call_sites: Enum.sum(for {_key, count} <- calls[name], do: count),
        files: Enum.sort(for {[file | _], _count} <- calls[name], uniq: true, do: file)
      })
    end)
    |> Enum.sort_by(&{&1.on_due != :fail, -&1.days, &1.tag})
  end

  # Only tags that have calls are marked.
  defp overdue_tags(findings) do
    for %{kind: :debt_tag, data: %{overdue: true, deadline: deadline}, key: [_, _, name]} = tag <-
          findings,
        do: {name, {tag, deadline}}
  end

  @doc false
  # Fails the outcome of the rule that has these `findings` when one is an overdue tag with
  # `on_due: :fail`, whatever the rule's tier: who sets that asks for the failure. A deadline that cannot
  # be told is never a pass, and fails in the same case.
  #
  # An update records what is counted and can settle no deadline, so there it is only for review.
  @spec judge(Outcome.t(), [Finding.t()], :local | :check | :update) :: Outcome.t()
  def judge(%Outcome{} = outcome, findings, mode) do
    late = for {_name, {_tag, %{on_due: :fail}}} = late <- overdue_tags(findings), do: late

    invalid =
      for %{kind: :debt_tag, data: %{invalid_deadline: %{on_due: on_due}}} <- findings, do: on_due

    status =
      cond do
        late != [] or :fail in invalid -> if mode == :update, do: :review, else: :fail
        invalid != [] -> :review
        true -> :pass
      end

    notes = late |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&late_note/1)

    judged = %{
      outcome
      | status: Tier.worst(outcome.status, status),
        notes: outcome.notes ++ notes
    }

    if late != [] or invalid != [], do: Outcome.add_reason(judged, :overdue), else: judged
  end

  defp late_note({name, {tag, overdue}}) do
    line = if tag.line, do: ":#{tag.line}", else: ""
    setting = if overdue.set_in == :tag, do: "on_due: :fail", else: "deadlines: [on_due: :fail]"

    "#{name} (#{tag.file}#{line}) is overdue (#{setting}): remove its calls or move until:"
  end
end
