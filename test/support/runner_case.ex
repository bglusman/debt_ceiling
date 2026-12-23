defmodule DebtCeiling.Test.RunnerCase do
  @moduledoc false
  # Tests of `DebtCeiling.Runner` with a stub source, each in a git repository of its own (`repo`).

  use ExUnit.CaseTemplate

  alias DebtCeiling.{Baseline, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  using do
    quote do
      import DebtCeiling.Test.RunnerCase
    end
  end

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    %{repo: repo}
  end

  # Writes `.debt_ceiling.exs` with these rules (each a keyword list; the source defaults to the stub).
  def config(repo, rules) do
    rules =
      Enum.map(rules, fn {name, spec} -> {name, Keyword.put_new(spec, :source, StubSource)} end)

    GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))
  end

  # Writes the stub's findings: `%{rule => %{file => count}}`, or a rule mapped to `{:error, msg}`.
  def stub(repo, by_rule) do
    map =
      Map.new(by_rule, fn
        {rule, counts} when is_map(counts) ->
          {rule,
           Enum.flat_map(Enum.sort(counts), fn {file, n} -> List.duplicate([file: file], n) end)}

        {rule, other} ->
          {rule, other}
      end)

    GitRepo.write(repo, "stub_findings.exs", inspect(map, limit: :infinity))
  end

  def baseline(repo, rule, rows) do
    rows = Map.new(rows, fn {file, n} -> {[file], n} end)

    GitRepo.write(
      repo,
      ".debt_ceiling/#{rule}.txt",
      Baseline.format(%Baseline{rule: rule, rows: rows})
    )
  end

  def baseline_text(repo, rule), do: File.read!(Path.join(repo, ".debt_ceiling/#{rule}.txt"))

  def committed(repo, rule) do
    {:ok, b} = Baseline.read(repo, rule)
    b
  end

  def run!(repo, opts) do
    assert {:ok, %Report{} = report} = Runner.run(repo, opts)
    report
  end

  def outcome(%Report{outcomes: outcomes}, rule), do: Enum.find(outcomes, &(&1.rule == rule))

  def conflict_markers(repo, rule) do
    GitRepo.write(
      repo,
      ".debt_ceiling/#{rule}.txt",
      "# rule: #{rule}\n# version: 1\n<<<<<<< HEAD\nlib/a.ex\t1\n=======\nlib/a.ex\t2\n>>>>>>> other\n"
    )
  end
end
