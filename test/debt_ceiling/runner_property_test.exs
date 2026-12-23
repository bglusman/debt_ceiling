defmodule DebtCeiling.RunnerPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  # Many small projects, one after another: over a minute on a busy machine.
  @moduletag timeout: 300_000

  alias DebtCeiling.{Baseline, Report, Runner}
  alias DebtCeiling.Test.StubSource

  @files ["lib/a.ex", "lib/b.ex", "lib/c.ex"]

  defp counts, do: StreamData.fixed_map(Map.new(@files, &{&1, StreamData.integer(0..4)}))

  defp step do
    StreamData.one_of([
      StreamData.tuple({StreamData.constant(:counts), counts()}),
      StreamData.tuple(
        {StreamData.constant(:run), StreamData.member_of([:local, :check, :update])}
      ),
      StreamData.constant(:conflict)
    ])
  end

  defp new_project do
    dir =
      Path.join(
        Path.expand(System.tmp_dir!()),
        "debt_ceiling_prop_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    # The default path every rule needs.
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, ".debt_ceiling.exs"), inspect(rules: [debt: [source: StubSource]]))
    dir
  end

  defp set_counts(dir, counts) do
    findings =
      Enum.flat_map(Enum.sort(counts), fn {file, n} -> List.duplicate([file: file], n) end)

    File.write!(Path.join(dir, "stub_findings.exs"), inspect(%{debt: findings}))
  end

  defp baseline_file(dir), do: Path.join(dir, ".debt_ceiling/debt.txt")

  defp committed_total(dir) do
    case Baseline.read(dir, :debt) do
      {:ok, baseline} -> Baseline.total(baseline)
      _ -> nil
    end
  end

  defp run!(dir, mode) do
    {:ok, report} = Runner.run(dir, mode: mode)
    report
  end

  defp summary(%Report{outcomes: [o]} = report),
    do: {Report.exit_status(report), o.status, o.total, o.baseline_total, o.error}

  # `update` then `check` on `dir`, returning the check's summary and the baseline file's text.
  defp update_then_check(dir) do
    run!(dir, :update)
    {summary(run!(dir, :check)), File.read!(baseline_file(dir))}
  end

  property "local never raises a total; update then check passes; a conflict changes nothing" do
    check all(
            initial <- counts(),
            steps <- StreamData.list_of(step(), max_length: 12),
            max_runs: 40
          ) do
      dir = new_project()
      clean = new_project()

      try do
        set_counts(dir, initial)

        Enum.reduce(steps, initial, fn
          {:counts, counts}, _counts ->
            set_counts(dir, counts)
            counts

          {:run, :local}, counts ->
            before = committed_total(dir)
            report = run!(dir, :local)
            after_run = committed_total(dir)
            counted = counts |> Map.values() |> Enum.sum()

            if is_integer(before) and is_integer(after_run),
              do: assert(after_run <= before)

            # A fall (or an equal total, or a missing file) is always written.
            if before == nil or counted <= before, do: assert(after_run == counted)

            for {:debt, old, new} <- report.written, is_integer(old), do: assert(new <= old)
            counts

          {:run, :check}, counts ->
            text = File.read(baseline_file(dir))
            run!(dir, :check)
            assert File.read(baseline_file(dir)) == text
            counts

          {:run, :update}, counts ->
            run!(dir, :update)
            assert Report.exit_status(run!(dir, :check)) == 0
            counts

          :conflict, counts ->
            File.cp!(Path.join(dir, "stub_findings.exs"), Path.join(clean, "stub_findings.exs"))
            File.rm_rf!(Path.join(clean, ".debt_ceiling"))

            if File.exists?(baseline_file(dir)) do
              File.mkdir_p!(Path.join(clean, ".debt_ceiling"))
              File.cp!(baseline_file(dir), baseline_file(clean))
            end

            expected = update_then_check(clean)

            File.mkdir_p!(Path.dirname(baseline_file(dir)))

            File.write!(
              baseline_file(dir),
              "# rule: debt\n# version: 1\n<<<<<<< HEAD\nlib/a.ex\t1\n=======\nlib/b.ex\t9\n>>>>>>> x\n"
            )

            assert update_then_check(dir) == expected
            counts
        end)
      after
        File.rm_rf!(dir)
        File.rm_rf!(clean)
      end
    end
  end
end
