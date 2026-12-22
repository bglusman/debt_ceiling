defmodule DebtCeiling.Format.Terminal do
  @moduledoc """
  Renders a `DebtCeiling.Report` for a terminal.

  Order: report notes and the rule lifecycle, then outcomes by status (`:fail`, `:review`, `:pass`) and
  rule name. A violation (a rise, or new ledger findings) shows the keys that rose and the rule's
  message. A grouped ceiling lists its groups that rose or are new, whatever its status, in place of
  their `new <group>: <total>` notes. The baselines the run wrote are not rendered here (the Mix task
  prints them); the JSON report carries them. Output never depends on the terminal width.
  """

  alias DebtCeiling.{Finding, Outcome, Report}

  @status_order %{fail: 0, review: 1, pass: 2}

  @doc """
  Renders `report` as iodata.

  Options: `ansi:` (default `IO.ANSI.enabled?/0`) turns colour on or off.
  """
  @spec render(Report.t(), keyword()) :: IO.chardata()
  def render(%Report{} = report, opts \\ []) do
    ansi? = Keyword.get_lazy(opts, :ansi, &IO.ANSI.enabled?/0)

    sections =
      [lifecycle(report.lifecycle), Enum.map(report.notes, &"Note: #{&1}")]
      |> List.flatten()
      |> Enum.concat(outcome_sections(report, ansi?))

    case sections do
      [] -> "No rules were run.\n"
      lines -> Enum.map(lines, &[&1, "\n"])
    end
  end

  @lifecycle_labels [
    new_rules: "New rules",
    removed_rules: "Removed rules",
    changed_rules: "Changed rules",
    missing_base_baselines: "Rules with no baseline on the base branch"
  ]

  defp lifecycle(lifecycle) do
    for {key, label} <- @lifecycle_labels,
        names = Map.get(lifecycle, key, []),
        names != [] do
      "#{label}: #{Enum.map_join(names, ", ", &to_string/1)}"
    end
  end

  defp outcome_sections(%Report{outcomes: outcomes, rules: rules}, ansi?) do
    outcomes
    |> Enum.sort_by(&{Map.fetch!(@status_order, &1.status), to_string(&1.rule)})
    |> Enum.flat_map(&outcome(&1, rules, ansi?))
  end

  # The risen keys and the rule's message belong to a violation (a rise, new ledger findings), not
  # to a rule that could not be evaluated or a --check failure about the committed file.
  defp outcome(%Outcome{} = o, rules, ansi?) do
    violation? = o.violation

    [header(o, ansi?)] ++
      if(o.error, do: ["  error: #{oneline(o.error)}"], else: []) ++
      if(violation?, do: Enum.map(o.rose, &rose/1), else: []) ++
      groups(o) ++
      Enum.map(o.new, &finding("+", &1)) ++
      Enum.map(o.resolved, &finding("-", &1)) ++
      signal_findings(o) ++
      Enum.map(notes(o), &"  note: #{oneline(&1)}") ++
      message(o, rules, violation?)
  end

  defp header(%Outcome{} = o, ansi?) do
    {label, color} =
      case o.status do
        :fail -> {"FAIL", :red}
        :review -> {"REVIEW", :yellow}
        :pass -> {"ok", :green}
      end

    "#{paint(label, color, ansi?)} #{o.rule}: #{counts(o)}"
  end

  defp counts(%Outcome{error: error, total: nil}) when is_binary(error), do: "error"
  defp counts(%Outcome{policy: :ceiling, total: nil}), do: "not counted"

  defp counts(%Outcome{policy: :ceiling} = o), do: totals(o.total, o.baseline_total, o.base_total)

  defp counts(%Outcome{policy: :ledger} = o),
    do:
      "#{o.total || length(o.findings)} findings (#{length(o.new)} new, #{length(o.resolved)} resolved)"

  defp counts(%Outcome{} = o), do: "#{o.total || length(o.findings)} findings"

  # `total (baseline n, base n)`, leaving out a side that has no total.
  defp totals(total, baseline_total, base_total) do
    extras =
      [baseline: baseline_total, base: base_total]
      |> Enum.filter(fn {_, v} -> is_integer(v) end)
      |> Enum.map_join(", ", fn {k, v} -> "#{k} #{v}" end)

    if extras == "", do: "#{total}", else: "#{total} (#{extras})"
  end

  # A new group's line says what its `new <group>: <total>` note says.
  defp notes(%Outcome{groups: groups, notes: notes}) do
    shown =
      for g <- groups, g.status == :new, into: MapSet.new(), do: "new #{g.group}: #{g.total}"

    Enum.reject(notes, &MapSet.member?(shown, &1))
  end

  # A grouped ceiling's groups that rose or are new.
  defp groups(%Outcome{groups: groups}) do
    for g <- groups, g.status in [:rose, :new] do
      "  #{g.status} #{oneline(g.group)}: #{totals(g.total, g.baseline_total, g.base_total)}"
    end
  end

  defp rose({key, old, new}), do: "  #{oneline(Enum.join(key, " "))}: #{old} -> #{new}"

  defp finding(sign, %Finding{} = f) do
    line = if f.line, do: ":#{f.line}", else: ""
    "  #{sign} #{oneline(f.file)}#{line} #{oneline(f.message)}"
  end

  defp signal_findings(%Outcome{policy: :signal, findings: findings}),
    do: Enum.map(findings, &finding("*", &1))

  defp signal_findings(%Outcome{}), do: []

  defp message(%Outcome{rule: name}, rules, true) do
    case rules[name] && Keyword.get(rules[name].opts, :message) do
      text when is_binary(text) -> ["  #{oneline(text)}"]
      _ -> []
    end
  end

  defp message(_outcome, _rules, false), do: []

  # One line: newlines become `\n`, other control characters (ESC included) become `\xNN`.
  defp oneline(text) do
    text
    |> String.replace("\n", "\\n")
    # The pattern matches one byte in 0x00-0x1F or 0x7F, so the match is always a single byte.
    |> String.replace(
      ~r/[\x00-\x1f\x7f]/,
      fn <<c>> ->
        "\\x" <> String.pad_leading(Integer.to_string(c, 16), 2, "0")
      end
    )
  end

  # `IO.ANSI.format/2` appends the reset itself.
  defp paint(text, color, true),
    do: IO.ANSI.format([color, text], true) |> IO.chardata_to_string()

  defp paint(text, _color, false), do: text
end
