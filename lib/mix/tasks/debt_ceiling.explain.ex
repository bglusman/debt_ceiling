defmodule Mix.Tasks.DebtCeiling.Explain do
  @shortdoc "Explains what one debt rule counts"

  @moduledoc """
  Prints a rule's message, its source, policy, tier and paths, and the source's own explanation when it
  has one.

      mix debt_ceiling.explain RULE

  Exit status: 0, or 1 when the rule or the config is missing.
  """

  use Mix.Task

  alias DebtCeiling.{Config, Rule, Runner}
  alias Mix.Tasks.DebtCeiling, as: Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("loadpaths")
    {_opts, positional} = Task.parse_with_args!(args, [])

    case positional do
      [name] -> explain(name)
      _ -> Task.fail!("usage: mix debt_ceiling.explain RULE")
    end
  end

  defp explain(name) do
    config =
      case Config.load(File.cwd!()) do
        {:ok, config} -> config
        {:error, :not_found} -> Task.fail!(Runner.no_config_message())
        {:error, message} -> Task.fail!(message)
      end

    case Enum.find(config.rules, &(Atom.to_string(&1.name) == name)) do
      %Rule{} = rule ->
        Mix.shell().info(describe(rule, config))

      nil ->
        known = Enum.map_join(config.rules, ", ", &Atom.to_string(&1.name))

        Task.fail!(
          "unknown rule #{inspect(name)}; configured rules: #{if known == "", do: "(none)", else: known}"
        )
    end
  end

  defp describe(%Rule{} = rule, config) do
    paths = rule.paths || config.paths

    [
      to_string(rule.name),
      "  message: #{rule.opts[:message] || "(none)"}",
      "  source: #{inspect(rule.source)}",
      "  policy: #{rule.policy}",
      "  tier: #{rule.tier}",
      "  paths: #{Enum.join(paths, ", ")}",
      "  exclude: #{exclude(rule, config)}"
    ]
    |> Enum.concat(source_explanation(rule))
    |> Enum.join("\n")
  end

  defp exclude(rule, config) do
    case config.exclude ++ rule.exclude do
      [] -> "(none)"
      globs -> Enum.join(globs, ", ")
    end
  end

  defp source_explanation(%Rule{source: source, opts: opts}) do
    if function_exported?(source, :explain, 1),
      do: ["", source.explain(opts)],
      else: []
  end
end
