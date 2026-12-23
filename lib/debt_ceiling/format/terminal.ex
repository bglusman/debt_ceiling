defmodule DebtCeiling.Format.Terminal do
  @moduledoc """
  Renders a `DebtCeiling.Report` for a terminal.

  Order: overdue debt, one line for each tag, the rule lifecycle and report notes, then outcomes by status
  (`:fail`, `:review`, `:pass`) and rule name. A violation (a rise, or new ledger findings) shows the keys
  that rose, with the lines counted there, and the rule's message. A grouped ceiling lists its groups that
  rose or are new, whatever its status, in place of their `new <group>: <total>` notes. The baselines the
  run wrote are not rendered here (the Mix task prints them); the JSON report carries them. Output never
  depends on the terminal width.
  """

  alias DebtCeiling.{Finding, Outcome, Report, Words}

  @status_order %{fail: 0, review: 1, pass: 2}

  @doc """
  Renders `report` as iodata.

  Options: `ansi:` (default `IO.ANSI.enabled?/0`) turns colour on or off.
  """
  @spec render(Report.t(), keyword()) :: IO.chardata()
  def render(%Report{} = report, opts \\ []) do
    ansi? = Keyword.get_lazy(opts, :ansi, &IO.ANSI.enabled?/0)

    sections =
      [lifecycle(report.lifecycle), Enum.map(report.notes, &"Note: #{oneline(&1)}")]
      |> List.flatten()
      |> Enum.concat(outcome_sections(report, ansi?))

    case sections do
      [] -> "No rules were run.\n"
      lines -> Enum.map(overdue(report, ansi?) ++ lines ++ rise_hint(report), &[&1, "\n"])
    end
  end

  # What to do about a rise that fails the run, said once. An update accepts rises, so it has nothing to say.
  defp rise_hint(%Report{mode: :update}), do: []

  defp rise_hint(%Report{outcomes: outcomes}) do
    # A reviewed rule that rose over its committed file has its own next step in its note.
    if Enum.any?(
         outcomes,
         &(&1.status == :fail and :rise in &1.reasons and :uncommitted_rise not in &1.reasons)
       ),
       do: [
         "",
         "Remove what was added. If the rise is agreed, mix help debt_ceiling.update says how to land it."
       ],
       else: []
  end

  defp overdue(%Report{overdue: []}, _ansi?), do: []

  defp overdue(%Report{overdue: entries, mode: mode}, ansi?) do
    # An update does not fail for a date.
    fails? = &(&1.on_due == :fail and mode != :update)
    color = if Enum.any?(entries, fails?), do: :red, else: :yellow

    [paint("Overdue debt", color, ansi?)] ++
      Enum.map(entries, &overdue_tag(&1, fails?.(&1))) ++ [""]
  end

  defp overdue_tag(entry, fails?) do
    oneline(
      "  #{entry.tag} was due #{entry.until} (#{Words.count(entry.days, "day")} ago): " <>
        "#{Words.reason(entry.reason)} #{Words.count(entry.call_sites, "call site")} in " <>
        "#{Words.some(entry.files)}." <>
        if(fails?, do: " Fails the run.", else: "") <> Words.use_instead(entry.instead)
    )
  end

  @lifecycle_labels [
    new_rules: "New rules",
    removed_rules: "Removed rules",
    changed_rules: "Changed rules",
    missing_base_baselines: "Rules with no baseline on the base branch",
    changed_settings: "Changed settings (they apply to the rules on debt tags)",
    raised_allowances: "Rules that now allow a rise (allow_rise: is new or higher)"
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
    message = if violation?, do: rule_message(o, rules)

    [header(o, ansi?)] ++
      if(o.error, do: ["  error: #{oneline(o.error)}"], else: []) ++
      if(violation?, do: Enum.map(o.rose, &rose(&1, o.findings)), else: []) ++
      groups(o) ++
      Enum.map(o.new, &finding("+", &1, message)) ++
      Enum.map(o.resolved, &finding("-", &1, message)) ++
      signal_findings(o, message) ++
      Enum.map(notes(o), &"  note: #{oneline(&1)}") ++
      if(message, do: ["  #{oneline(message)}"], else: [])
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
      "#{Words.count(o.total || length(o.findings), "finding")} (#{length(o.new)} new, #{length(o.resolved)} resolved)"

  defp counts(%Outcome{policy: :signal} = o) do
    over = Enum.count(o.findings, &(&1.violation == true))
    "#{Words.count(o.total || length(o.findings), "finding")}, #{over} over the limit"
  end

  defp counts(%Outcome{} = o), do: Words.count(o.total || length(o.findings), "finding")

  # `total (baseline n, base n)`, leaving out a side that has no total.
  defp totals(total, baseline_total, base_total) do
    extras =
      [baseline: baseline_total, base: base_total]
      |> Enum.filter(fn {_, v} -> is_integer(v) end)
      |> Enum.map(fn {k, v} -> "#{k} #{v}" end)
      |> Enum.join(", ")

    if extras == "", do: "#{total}", else: "#{total} (#{extras})"
  end

  # A group's line says what the notes `group_notes` hold say.
  defp notes(%Outcome{notes: notes, group_notes: group_notes}), do: notes -- group_notes

  # A grouped ceiling's groups that rose or are new. A debt tag's group says why the code is debt and what
  # to use instead, which the tag's own finding holds.
  defp groups(%Outcome{groups: groups, findings: findings}) do
    tags = for %{kind: :debt_tag, key: key} = f <- findings, into: %{}, do: {List.last(key), f}

    for g <- groups, g.status in [:rose, :new] do
      tag = tags[g.group]
      counts = totals(g.total, g.baseline_total, g.base_total)
      "  #{g.status} #{oneline(g.group)}: #{counts}#{why(tag)}"
    end
  end

  defp why(nil), do: ""

  defp why(%Finding{data: data}) do
    reason = if data[:reason], do: Words.reason(data[:reason]), else: "no reason given."
    oneline(": " <> reason <> Words.use_instead(data[:instead]))
  end

  defp rose({key, old, new}, findings),
    do: "  #{oneline(Enum.join(key, " "))}: #{old} -> #{new}#{lines(key, findings)}"

  @max_lines 10

  # Which of a row's findings are new is not known (a baseline holds counts), so all their lines are
  # listed. A key that does not name the file cannot say where the lines are. Findings that do not each
  # count 1 are counted too, so that their number is not read as the row's.
  defp lines(key, findings) do
    mine = for f <- findings, f.key == key, do: f
    lines = for f <- mine, f.file in key, f.line, uniq: true, do: f.line
    counted = if Enum.all?(mine, &(&1.count == 1)), do: [], else: [Words.count(mine, "finding")]

    # A call a template makes has no line in its caller's file: it says where it is written.
    place = lines_text(lines |> Enum.sort() |> Enum.split(@max_lines))
    shown = counted ++ place

    if(shown == [], do: "", else: " (#{Enum.join(shown, ", ")})") <> written_at(key, findings)
  end

  defp written_at(key, findings) do
    places =
      for %Finding{key: ^key, data: %{at: %{file: file, line: line}}} <- findings,
          uniq: true,
          do: "#{file}:#{line}"

    if places == [], do: "", else: " (at #{Enum.join(Enum.sort(places), ", ")})"
  end

  defp lines_text(split) do
    case split do
      {[], []} -> []
      {[line], []} -> ["line #{line}"]
      {lines, []} -> ["lines #{Enum.join(lines, ", ")}"]
      {lines, more} -> ["lines #{Enum.join(lines, ", ")} and #{length(more)} more"]
    end
  end

  # `rule_message` is the message printed below the findings, if any: one that says the same is left
  # to it.
  defp finding(sign, %Finding{} = f, rule_message) do
    line = if f.line, do: ":#{f.line}", else: ""
    message = if f.message == rule_message, do: "", else: " " <> oneline(f.message)
    "  #{sign} #{oneline(f.file)}#{line}#{message}"
  end

  defp signal_findings(%Outcome{policy: :signal, findings: findings}, rule_message),
    do: Enum.map(findings, &finding("*", &1, rule_message))

  defp signal_findings(%Outcome{}, _rule_message), do: []

  defp rule_message(%Outcome{rule: name}, rules) do
    case rules[name] && Keyword.get(rules[name].opts, :message) do
      text when is_binary(text) -> text
      _ -> nil
    end
  end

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
