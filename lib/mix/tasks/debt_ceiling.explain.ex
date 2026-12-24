defmodule Mix.Tasks.DebtCeiling.Explain do
  @shortdoc "Explains what one debt rule counts"

  @moduledoc """
  Prints a rule's message, its source, policy, tier, `allow_rise:`, `allowed_in:` and `exempt_marker:` where
  it has them, its paths and exclusions, and the source's own explanation when it has one.

      mix debt_ceiling.explain RULE

  The project is compiled first when a rule's source is a module of its own.

  Exit status: 0, or 1 when the rule or the config is missing.
  """

  use Mix.Task

  alias DebtCeiling.{CLI, Rule}

  @impl Mix.Task
  def run(args) do
    CLI.prepare_project()
    {_opts, positional} = CLI.parse_with_args!(args, [])

    case positional do
      [name] -> explain(name)
      _ -> CLI.fail!("usage: mix debt_ceiling.explain RULE")
    end
  end

  defp explain(name) do
    config = CLI.load_config!()

    case Enum.find(config.rules, &(Atom.to_string(&1.name) == name)) do
      %Rule{} = rule ->
        Mix.shell().info(describe(rule, config))

      nil ->
        known = Enum.map_join(config.rules, ", ", &Atom.to_string(&1.name))

        CLI.fail!(
          "unknown rule #{name}; configured rules: #{if known == "", do: "(none)", else: known}"
        )
    end
  end

  defp describe(%Rule{} = rule, config) do
    [
      to_string(rule.name),
      message(rule.opts[:message]),
      "  source: #{inspect(rule.source)}",
      "  policy: #{rule.policy}",
      "  tier: #{rule.tier}"
    ]
    |> Enum.concat(allowance(rule))
    |> Enum.concat(file_keys(rule))
    |> Enum.concat([
      "  paths: #{list(rule.paths || config.paths)}",
      "  exclude: #{list(config.exclude ++ rule.exclude)}"
    ])
    |> Enum.concat(source_explanation(rule))
    |> Enum.join("\n")
  end

  # The author's lines, the next ones under the first. Nothing else of the text can start a line.
  defp message(text) when is_binary(text) do
    case DebtCeiling.Words.author_lines(text) do
      [] ->
        "  message: (none)"

      [first | rest] ->
        Enum.join(
          ["  message: #{first}" | Enum.map(rest, &if(&1 == "", do: "", else: "    #{&1}"))],
          "\n"
        )
    end
  end

  defp message(_none), do: "  message: (none)"

  # A rise against the base branch is a review up to this total, which a reviewer should know of.
  defp allowance(%Rule{} = rule) do
    case DebtCeiling.Policy.Ceiling.allowance(rule) do
      nil ->
        []

      %{to: to, reason: reason} ->
        [
          "  allow_rise: a rise of the total against the base branch is reviewed, not refused, up to " <>
            "#{to}, for any pull request until the line is deleted: #{DebtCeiling.Words.one_line(reason)}"
        ]
    end
  end

  # What the runner leaves out and exempts for a source that reads files; a source that takes these keys
  # itself says so in its own explanation.
  defp file_keys(%Rule{} = rule) do
    Enum.reject(
      [
        rule.allowed_in != [] && "  allowed_in: #{list(rule.allowed_in)}",
        rule.exempt_marker && "  exempt_marker: #{inspect(rule.exempt_marker)}"
      ],
      &(&1 in [false, nil])
    )
  end

  defp list([]), do: "(none)"
  defp list(entries), do: Enum.join(entries, ", ")

  # A source's explain/1 that raises or returns no text is an error naming the module, not a crash.
  defp source_explanation(%Rule{source: source, opts: opts}) do
    if function_exported?(source, :explain, 1) do
      case source.explain(opts) do
        text when is_binary(text) -> ["", text]
        other -> fail_explain(source, "returned #{inspect(other)}; expected a string")
      end
    else
      []
    end
  rescue
    e -> fail_explain(source, "raised: #{Exception.message(e)}")
  catch
    kind, value -> fail_explain(source, "failed: #{Exception.format_banner(kind, value)}")
  end

  defp fail_explain(source, what), do: CLI.fail!("#{inspect(source)}.explain/1 #{what}")
end
