defmodule DebtCeiling.MixProject do
  use Mix.Project

  @version "0.1.0-alpha.1"
  @source_url "https://github.com/bglusman/debt_ceiling"

  def project do
    [
      app: :debt_ceiling,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/fixtures/"],
      deps: deps(),
      description: "A ratchet for technical debt: debt may fall but never rise.",
      package: package(),
      docs: docs(),
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:stream_data, "~> 1.1", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      # Only for `mix debt_ceiling.install`: everything else works without it. The tests also use the
      # Jason it brings, to read the JSON report (Elixir's own JSON is new in 1.18).
      {:igniter, "~> 0.6 and >= 0.6.11", optional: true}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "elixir-v#{@version}",
      # ExDoc lists the Mix tasks on their own.
      groups_for_modules: [
        "Running rules": [DebtCeiling, DebtCeiling.Config, DebtCeiling.Rule, DebtCeiling.Runner],
        "Built-in sources": [DebtCeiling.Sources.Pattern, DebtCeiling.Sources.Regex],
        "Debt tags": [
          DebtCeiling.Tags,
          DebtCeiling.Tags.Tag,
          DebtCeiling.Tracer,
          DebtCeiling.Sources.DebtTags
        ],
        "Writing a source": [DebtCeiling.Source, DebtCeiling.Context, DebtCeiling.Finding],
        Reports: [
          DebtCeiling.Report,
          DebtCeiling.Outcome,
          DebtCeiling.Format.JSON,
          DebtCeiling.Format.Terminal
        ]
      ]
    ]
  end
end
