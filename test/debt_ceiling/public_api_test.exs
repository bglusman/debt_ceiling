defmodule DebtCeiling.PublicAPITest do
  use ExUnit.Case, async: true

  @public [
    DebtCeiling,
    DebtCeiling.Config,
    DebtCeiling.Context,
    DebtCeiling.Finding,
    DebtCeiling.Outcome,
    DebtCeiling.Report,
    DebtCeiling.Rule,
    DebtCeiling.Runner,
    DebtCeiling.Source,
    DebtCeiling.Sources.DebtTags,
    DebtCeiling.Sources.Pattern,
    DebtCeiling.Sources.Regex,
    DebtCeiling.Tags,
    DebtCeiling.Tags.Tag,
    DebtCeiling.Tracer,
    DebtCeiling.Format.JSON,
    DebtCeiling.Format.Terminal,
    Mix.Tasks.Compile.DebtCeiling,
    Mix.Tasks.DebtCeiling,
    Mix.Tasks.DebtCeiling.Explain,
    Mix.Tasks.DebtCeiling.Install,
    Mix.Tasks.DebtCeiling.Report,
    Mix.Tasks.DebtCeiling.Update
  ]

  defp moduledoc(module) do
    {:docs_v1, _, _, _, moduledoc, _, _} = Code.fetch_docs(module)
    moduledoc
  end

  test "exactly the documented modules are public" do
    {:ok, modules} = :application.get_key(:debt_ceiling, :modules)

    public =
      modules
      |> Enum.reject(&(to_string(&1.module_info(:compile)[:source]) =~ "/test/support/"))
      |> Enum.filter(&match?(%{}, moduledoc(&1)))
      |> Enum.sort()

    assert public == Enum.sort(@public)
  end

  # Third parties implement sources; the policies are the runner's, so they stay out of the API (the
  # ceiling policy takes the private baseline struct).
  test "the policies are private" do
    for module <- [
          DebtCeiling.Policy.Ceiling,
          DebtCeiling.Policy.Ledger,
          DebtCeiling.Policy.Signal,
          DebtCeiling.Policy.Tier
        ] do
      assert moduledoc(module) == :hidden, inspect(module)
    end
  end

  test "the docs group every public module but the Mix tasks, each once" do
    grouped =
      Mix.Project.config()[:docs].()[:groups_for_modules]
      |> Keyword.values()
      |> Enum.concat()

    tasks = Enum.filter(@public, &String.starts_with?(inspect(&1), "Mix.Tasks."))
    assert Enum.sort(grouped) == Enum.sort(@public -- tasks)
  end

  test "public moduledocs do not cite the design spec's sections" do
    for module <- @public, %{"en" => text} = moduledoc(module) do
      refute text =~ ~r/\b(spec|section) \d/i, "#{inspect(module)} cites the spec"
    end
  end
end
