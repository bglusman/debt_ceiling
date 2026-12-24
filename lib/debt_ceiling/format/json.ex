defmodule DebtCeiling.Format.JSON do
  @moduledoc """
  Renders a `DebtCeiling.Report` as JSON (schema 1).

  Output is deterministic: objects are written with keys in alphabetical order. A finding's `data` is
  converted so that JSON can hold it: keys and atoms become strings, and values JSON cannot encode
  (tuples, structs, PIDs, references, functions) are rendered with `inspect/1`, at any depth, but a date
  or time is written as ISO 8601 (`"2027-06-30"`). A key that is not a string, and whose name another key
  of the same map has, gets a leading `:`, so both are kept.

  A ledger finding's `state` is `"new"` when its fingerprint is among the outcome's new findings,
  `"changed"` when it is among the changed ones (present on both sides with different data) and not
  new, `"existing"` otherwise, and `"resolved"` for the base findings HEAD no longer has. A `rose`
  entry is `{"key", "before", "counted"}`: `before` is the base branch's row when the total rose
  against the base branch, otherwise the committed row.

  `lifecycle` lists rule names as `new_rules`, `removed_rules`, `changed_rules`, `missing_base_baselines`
  and `raised_allowances` (the rules whose `allow_rise:` is new or has a higher `to` than the base side's),
  and `changed_settings`: the top-level `"strict"`, `"deadlines"` and `"debt_tags"` that differ from the base
  side's, which also puts the rules on debt tags in `changed_rules`.

  `today` is the date the run took for today. `overdue` is the report's (see `DebtCeiling.Report`): each
  entry is `{"tag", "tag_file", "tag_line", "until", "days", "reason", "call_sites", "files", "on_due"}`,
  with every file. It is empty, too, when the calls were not counted: no rule on `:debt_tags` ran, or that
  rule has an `error`.

  In the findings of a rule on `:debt_tags`, `data.overdue` is a boolean on both kinds: a call of an overdue
  tag (kind `"debt_call"`) has `true`. The tag's own finding (kind `"debt_tag"`) has what the tag says,
  `reason`, `instead` and `until`, and `overdue` is `true` while it is called after its date; `deadline` is then
  `{"until", "days", "reason", "on_due", "set_in"}`, where `set_in` says where `on_due` is from: `"tag"`
  (the tag's own), `"deadlines"` (the config's `deadlines:`) or `"default"` (neither says, so it is
  `"warn"`), and `null` when it is not overdue. `invalid_deadline` is `{"problems", "on_due"}` when the tag has problems that may hide a
  deadline.

  Each rule has `"reasons"`, a list of why it is not simply passing, out of `"rise"`, `"uncommitted_rise"`,
  `"uncommitted_fall"`, `"stale_baseline"`, `"no_baseline"`, `"overdue"`, `"error"` and `"violation"` (see `DebtCeiling.Outcome`); it is empty for a
  rule that passes. Each finding has `"violation"`, true where a signal source judged it over its limit, and
  `"count"`, what it adds to its key's row in a ceiling's baseline (1, unless the source says otherwise; a debt
  tag's own finding has 0). A ceiling's `"total"` is the sum of the counts, so it is not the number of
  findings where they differ.

  `allow_rise` is null unless the rule sets `allow_rise:` (a hard ceiling rule): `{"to", "reason",
  "applied", "left"}`, where `applied` is true when it is why a rise against the base branch did not fail
  (a `"review"`; never for a rule whose `"status"` is `"fail"`; `"violation"` stays true and the rule's
  `"notes"` say what was allowed) and `left` is what the base branch's total leaves under `to`, null without
  a base total.

  `groups` lists a grouped ceiling's groups (empty for other rules), each
  `{"group", "total", "baseline_total", "base_total", "base", "status"}`: `baseline_total` is null when the
  committed baseline lacks the group, `base_total` is a number or null, never a word, and `base` says why
  it is null: `"known"` (it is a number), `"missing"` (the base side lacks the group) or `"unknown"` (no base,
  or one whose groups are unknown), and `status` is `"pass"`, `"rose"`, `"new"` or
  `"gone"` (it has no findings left; the rule's `notes` say what that means).
  """

  alias DebtCeiling.{Finding, Outcome, Report}

  @doc "Renders `report` as a JSON string."
  @spec render(Report.t()) :: String.t()
  def render(%Report{} = report) do
    report |> to_term() |> encode() |> IO.iodata_to_binary()
  end

  defp to_term(%Report{} = r) do
    %{
      "schema" => 1,
      "mode" => to_string(r.mode),
      "base" => base(r.base),
      "lifecycle" => lifecycle(r.lifecycle),
      "today" => r.today && Date.to_iso8601(r.today),
      "overdue" => Enum.map(r.overdue, &overdue/1),
      "written" =>
        Enum.map(r.written, fn {rule, old, new} ->
          %{"rule" => to_string(rule), "old" => old, "new" => new}
        end),
      "notes" => r.notes,
      "rules" => Enum.map(r.outcomes, &outcome/1)
    }
  end

  defp overdue(entry) do
    %{
      "tag" => text(entry.tag),
      "tag_file" => text(entry.tag_file),
      "tag_line" => entry.tag_line,
      "until" => Date.to_iso8601(entry.until),
      "days" => entry.days,
      "reason" => text(entry.reason),
      "instead" => text(entry.instead),
      "call_sites" => entry.call_sites,
      "files" => Enum.map(entry.files, &text/1),
      "on_due" => to_string(entry.on_due)
    }
  end

  defp lifecycle(lifecycle) do
    Map.new(
      [
        :new_rules,
        :removed_rules,
        :changed_rules,
        :missing_base_baselines,
        :changed_settings,
        :raised_allowances
      ],
      fn key ->
        {to_string(key), lifecycle |> Map.get(key, []) |> Enum.map(&to_string/1)}
      end
    )
  end

  defp base(nil), do: nil

  defp base(base) do
    %{
      "ref" => text(base.ref),
      "commit" => base.commit,
      "mode" => to_string(base.mode),
      "behind" => base.behind?
    }
  end

  defp outcome(%Outcome{} = o) do
    %{
      "name" => to_string(o.rule),
      "policy" => to_string(o.policy),
      "tier" => to_string(o.tier),
      "status" => to_string(o.status),
      "total" => o.total,
      "baseline_total" => o.baseline_total,
      "base_total" => o.base_total,
      "rose" =>
        Enum.map(o.rose, fn {key, before, counted} ->
          %{"key" => Enum.map(key, &text/1), "before" => before, "counted" => counted}
        end),
      "groups" => Enum.map(o.groups, &group/1),
      "allow_rise" => allow_rise(o.allow_rise),
      "violation" => o.violation,
      "error" => text(o.error),
      "notes" => Enum.map(o.notes, &text/1),
      "reasons" => Enum.map(o.reasons, &to_string/1),
      "findings" => findings(o)
    }
  end

  defp allow_rise(nil), do: nil

  defp allow_rise(%{to: to, reason: reason, applied: applied, left: left}),
    do: %{"to" => to, "reason" => text(reason), "applied" => applied, "left" => left}

  defp group(g) do
    %{
      "group" => text(g.group),
      "total" => g.total,
      "baseline_total" => g.baseline_total,
      "base_total" => g.base_total,
      "base" => to_string(g.base),
      "status" => to_string(g.status)
    }
  end

  defp findings(%Outcome{policy: :ledger} = o) do
    new = MapSet.new(o.new, & &1.fingerprint)
    changed = MapSet.new(o.changed, & &1.fingerprint)

    current =
      Enum.map(o.findings, fn f ->
        state =
          cond do
            MapSet.member?(new, f.fingerprint) -> "new"
            MapSet.member?(changed, f.fingerprint) -> "changed"
            true -> "existing"
          end

        finding(f, state)
      end)

    current ++ Enum.map(o.resolved, &finding(&1, "resolved"))
  end

  defp findings(%Outcome{} = o), do: Enum.map(o.findings, &finding(&1, nil))

  defp finding(%Finding{} = f, state) do
    %{
      "rule" => to_string(f.rule),
      "kind" => to_string(f.kind),
      "file" => text(f.file),
      "line" => f.line,
      "key" => Enum.map(f.key, &text/1),
      "scope" => scope(f.scope),
      "message" => text(f.message),
      "fingerprint" => f.fingerprint,
      "violation" => f.violation,
      "count" => f.count,
      "data" => json_value(f.data),
      "state" => state
    }
  end

  # A binary that is not valid UTF-8 cannot be encoded, so it is shown with `inspect/1`.
  defp text(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: inspect(value))

  defp text(value), do: value

  defp scope(nil), do: nil
  defp scope({module, :body}), do: "#{inspect(module)} (body)"
  defp scope({module, fun, arity}), do: Exception.format_mfa(module, fun, arity)
  defp scope({module, fun}), do: "#{inspect(module)}.#{fun}"

  defp json_value(nil), do: nil
  defp json_value(value) when is_boolean(value) or is_number(value), do: value
  defp json_value(value) when is_binary(value), do: text(value)
  defp json_value(value) when is_atom(value), do: Atom.to_string(value)

  defp json_value(%struct{} = time) when struct in [Date, Time, NaiveDateTime, DateTime],
    do: if(iso?(time), do: struct.to_iso8601(time), else: inspect(time))

  defp json_value(%_{} = struct), do: inspect(struct)

  defp json_value(map) when is_map(map) do
    # String keys come first, so they keep their names.
    map
    |> Enum.sort_by(fn {k, _} -> {not is_binary(k), k} end)
    |> Enum.reduce(%{}, fn {k, v}, acc -> Map.put(acc, free_key(key(k), acc), json_value(v)) end)
  end

  defp json_value(list) when is_list(list),
    do: if(List.improper?(list), do: inspect(list), else: Enum.map(list, &json_value/1))

  defp json_value(other), do: inspect(other)

  # A source may return a struct with anything in its fields, which could not be written.
  defp iso?(%{calendar: Calendar.ISO} = time),
    do: iso_date?(time) and iso_time?(time) and iso_offset?(time)

  defp iso?(_time), do: false

  defp iso_date?(%{year: y, month: m, day: d}),
    do: Enum.all?([y, m, d], &is_integer/1) and Calendar.ISO.valid_date?(y, m, d)

  defp iso_date?(_time), do: true

  defp iso_time?(%{hour: h, minute: m, second: s, microsecond: {us, digits}}),
    do:
      Enum.all?([h, m, s, us, digits], &is_integer/1) and
        Calendar.ISO.valid_time?(h, m, s, {us, digits})

  defp iso_time?(time), do: not is_map_key(time, :hour)

  defp iso_offset?(%{utc_offset: utc, std_offset: std}), do: is_integer(utc) and is_integer(std)
  defp iso_offset?(_time), do: true

  defp key(k) when is_binary(k), do: text(k)
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k)

  defp free_key(name, taken),
    do: if(is_map_key(taken, name), do: free_key(":" <> name, taken), else: name)

  # Elixir's own `JSON` is new in 1.18, and Erlang's `:json` in OTP 27. `to_term/1` leaves only the types
  # below, so this short encoder keeps older versions working without a dependency. It writes maps with
  # their keys in alphabetical order.
  defp encode(nil), do: "null"
  defp encode(value) when is_boolean(value), do: Atom.to_string(value)
  defp encode(value) when is_atom(value), do: value |> Atom.to_string() |> encode()
  defp encode(value) when is_integer(value), do: Integer.to_string(value)
  defp encode(value) when is_float(value), do: Float.to_string(value)

  defp encode(value) when is_binary(value) do
    # Whatever string got here, a source's own fingerprint included, the output must be UTF-8.
    value = text(value)
    [?", escape(value, value, 0, 0), ?"]
  end

  defp encode(list) when is_list(list), do: [?[, list |> Enum.map(&encode/1) |> commas(), ?]]

  defp encode(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [encode(k), ?:, encode(v)] end)

    [?{, commas(pairs), ?}]
  end

  defp commas(items), do: Enum.intersperse(items, ?,)

  # JSON requires escapes for the quote, the backslash and the control characters below U+0020 only.
  # Those are single bytes in UTF-8, so the runs between them are copied as they are.
  defp escape(<<byte, rest::binary>>, all, start, len) when byte in [?", ?\\] or byte < 0x20 do
    [binary_part(all, start, len), escape_byte(byte) | escape(rest, all, start + len + 1, 0)]
  end

  defp escape(<<_, rest::binary>>, all, start, len), do: escape(rest, all, start, len + 1)
  defp escape(<<>>, all, start, len), do: [binary_part(all, start, len)]

  defp escape_byte(?"), do: ~S(\")
  defp escape_byte(?\\), do: ~S(\\)
  defp escape_byte(?\n), do: ~S(\n)
  defp escape_byte(?\r), do: ~S(\r)
  defp escape_byte(?\t), do: ~S(\t)

  defp escape_byte(byte),
    do: [
      "\\u00",
      byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
    ]
end
