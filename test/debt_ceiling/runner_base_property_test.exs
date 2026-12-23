defmodule DebtCeiling.RunnerBasePropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  # Each run makes a repository and dozens of git calls; on a loaded machine or a slow runner (macOS)
  # the whole property can pass ExUnit's 60 s default, which is no statement about the code.
  @moduletag timeout: 300_000

  alias DebtCeiling.{Baseline, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  @files ["lib/a.ex", "lib/b.ex"]

  defp counts, do: StreamData.fixed_map(Map.new(@files, &{&1, StreamData.integer(0..3)}))

  # What a branch may do before its PR is checked: change the debt, delete the baseline, run the
  # local check or update (which may write a rise), or hand-write a baseline.
  defp step do
    StreamData.one_of([
      StreamData.tuple({StreamData.constant(:counts), counts()}),
      StreamData.constant(:delete_baseline),
      StreamData.tuple({StreamData.constant(:run), StreamData.member_of([:local, :update])}),
      StreamData.tuple({StreamData.constant(:write_baseline), counts()})
    ])
  end

  defp set_counts(repo, counts) do
    findings =
      Enum.flat_map(Enum.sort(counts), fn {file, n} -> List.duplicate([file: file], n) end)

    GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: findings}))
  end

  defp total(counts), do: counts |> Map.values() |> Enum.sum()

  defp baseline_file(repo), do: Path.join(repo, ".debt_ceiling/debt.txt")

  defp committed_total(repo) do
    case Baseline.read(repo, :debt) do
      {:ok, baseline} -> Baseline.total(baseline)
      _ -> nil
    end
  end

  defp apply_step({:counts, counts}, repo, _counts) do
    set_counts(repo, counts)
    counts
  end

  defp apply_step(:delete_baseline, repo, counts) do
    File.rm(baseline_file(repo))
    counts
  end

  defp apply_step({:run, mode}, repo, counts) do
    {:ok, _report} = Runner.run(repo, mode: mode)
    counts
  end

  defp apply_step({:write_baseline, rows}, repo, counts) do
    rows = for {file, n} <- rows, n > 0, into: %{}, do: {[file], n}

    GitRepo.write(
      repo,
      ".debt_ceiling/debt.txt",
      Baseline.format(%Baseline{rule: :debt, rows: rows})
    )

    counts
  end

  # Checks a PR the way CI does: on a merge ref whose first parent is main's tip. A PR that passes is
  # merged, so main moves to the merge ref.
  defp check_pr(repo, index, steps, {ceiling, counts}) do
    GitRepo.checkout(repo, "main")
    GitRepo.branch(repo, "pr-#{index}")
    counts = Enum.reduce(steps, counts, &apply_step(&1, repo, &2))
    GitRepo.git(repo, ["add", "-A"])
    GitRepo.git(repo, ["commit", "-q", "--allow-empty", "-m", "pr #{index}"])

    GitRepo.git(repo, ["checkout", "-q", "-b", "merge-#{index}", "main"])
    GitRepo.merge_no_ff(repo, "pr-#{index}")

    {:ok, report} = Runner.run(repo, mode: :check, base: "main")

    if Report.exit_status(report) == 0 do
      # A passing PR lands a baseline that is its counted total, at or below main's ceiling.
      assert committed_total(repo) == total(counts)
      assert total(counts) <= ceiling
      GitRepo.git(repo, ["branch", "-f", "main", "HEAD"])
      GitRepo.checkout(repo, "main")
      {total(counts), counts}
    else
      GitRepo.checkout(repo, "main")
      {ceiling, main_counts(repo)}
    end
  end

  defp main_counts(repo) do
    {map, _} = Code.eval_file(Path.join(repo, "stub_findings.exs"))

    Map.new(@files, fn file ->
      {file, Enum.count(Map.get(map, :debt, []), &(&1[:file] == file))}
    end)
  end

  property "--base reports every rise a committed baseline hides, across PRs" do
    check all(
            initial <- counts(),
            prs <- StreamData.list_of(StreamData.list_of(step(), max_length: 4), length: 1..3),
            max_runs: 15
          ) do
      repo = GitRepo.new()

      try do
        GitRepo.write(repo, ".debt_ceiling.exs", inspect(rules: [debt: [source: StubSource]]))
        set_counts(repo, initial)
        {:ok, _} = Runner.run(repo, mode: :local)
        GitRepo.commit(repo, "main")
        assert committed_total(repo) == total(initial)

        prs
        |> Enum.with_index()
        |> Enum.reduce({total(initial), initial}, fn {steps, index}, state ->
          check_pr(repo, index, steps, state)
        end)
      after
        GitRepo.cleanup(repo)
      end
    end
  end
end
