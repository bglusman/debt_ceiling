defmodule DebtCeiling.Format.JSON do
  @moduledoc """
  Renders a `DebtCeiling.Report` as JSON (schema 1).

  Output is deterministic: objects are written with keys in alphabetical order. A finding's `data` is
  converted so that JSON can hold it: keys and atoms become strings, and values JSON cannot encode
  (tuples, structs, PIDs, references, functions) are rendered with `inspect/1`, at any depth.
  """

  alias DebtCeiling.{Finding, Outcome, Report}

  @doc "Renders `report` as a JSON string."
  @spec render(Report.t()) :: String.t()
  def render(%Report{} = report) do
    report |> to_term() |> JSON.encode!(&encode_sorted/2)
  end

  defp to_term(%Report{} = r) do
    %{
      "schema" => 1,
      "mode" => to_string(r.mode),
      "base" => base(r.base),
      "lifecycle" => lifecycle(r.lifecycle),
      "written" =>
        Enum.map(r.written, fn {rule, old, new} ->
          %{"rule" => to_string(rule), "old" => old, "new" => new}
        end),
      "notes" => r.notes,
      "rules" => Enum.map(r.outcomes, &outcome/1)
    }
  end

  defp lifecycle(lifecycle) do
    Map.new([:new_rules, :removed_rules, :changed_rules, :missing_base_baselines], fn key ->
      {to_string(key), lifecycle |> Map.get(key, []) |> Enum.map(&to_string/1)}
    end)
  end

  defp base(nil), do: nil

  defp base(base),
    do: %{"commit" => base.commit, "mode" => to_string(base.mode), "behind" => base.behind?}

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
        Enum.map(o.rose, fn {key, committed, counted} ->
          %{"key" => Enum.map(key, &text/1), "committed" => committed, "counted" => counted}
        end),
      "violation" => o.violation,
      "error" => text(o.error),
      "notes" => Enum.map(o.notes, &text/1),
      "findings" => findings(o)
    }
  end

  defp findings(%Outcome{policy: :ledger} = o) do
    current =
      Enum.map(o.findings, &finding(&1, if(&1 in o.new, do: "new", else: "existing")))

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
  defp scope({module, fun, arity}), do: "#{inspect(module)}.#{fun}/#{arity}"

  defp json_value(nil), do: nil
  defp json_value(value) when is_boolean(value) or is_number(value), do: value
  defp json_value(value) when is_binary(value), do: text(value)
  defp json_value(value) when is_atom(value), do: Atom.to_string(value)
  defp json_value(%_{} = struct), do: inspect(struct)

  defp json_value(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {key(k), json_value(v)} end)

  defp json_value(list) when is_list(list),
    do: if(List.improper?(list), do: inspect(list), else: Enum.map(list, &json_value/1))

  defp json_value(other), do: inspect(other)

  defp key(k) when is_binary(k), do: text(k)
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k)

  # Writes maps with their keys in alphabetical order; everything else as the default encoder does.
  defp encode_sorted(map, encoder) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [JSON.encode!(k), ?:, encoder.(v, encoder)] end)
      |> Enum.intersperse(?,)

    [?{, pairs, ?}]
  end

  defp encode_sorted(other, encoder), do: JSON.protocol_encode(other, encoder)
end
