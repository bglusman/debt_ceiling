defmodule DebtCeiling.Runner.AllowRiseTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # `allow_rise:` of a hard rule against the base branch, in a run.

  alias DebtCeiling.{Outcome, Report}
  alias DebtCeiling.Test.GitRepo

  @allow [to: 4, reason: "tenant migration, paid back in January"]

  # A base branch `main` with `base` findings, and a `feature` branch on it with this config.
  defp branch(repo, base, rule_opts) do
    config(repo, debt: [])
    stub(repo, %{debt: %{"lib/a.ex" => base}})
    baseline(repo, :debt, %{"lib/a.ex" => base})
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    config(repo, debt: rule_opts)
  end

  # What a person commits for an agreed rise: the code, and the baseline `mix debt_ceiling.update` wrote.
  defp commit_count(repo, count) do
    stub(repo, %{debt: %{"lib/a.ex" => count}})
    baseline(repo, :debt, %{"lib/a.ex" => count})
    GitRepo.commit(repo, "count #{count}")
  end

  defp check(repo), do: run!(repo, mode: :check, base: "main")

  test "an agreed rise within `to` is a review, and passes the run", %{repo: repo} do
    branch(repo, 2, allow_rise: @allow)
    commit_count(repo, 4)

    report = check(repo)

    assert %Outcome{status: :review, violation: true, reasons: [:rise], total: 4, base_total: 2} =
             outcome(report, :debt)

    assert %{to: 4, applied: true} = outcome(report, :debt).allow_rise
    assert Report.exit_status(report) == 0
    assert report.lifecycle.raised_allowances == [:debt]
    assert report.lifecycle.changed_rules == [:debt]

    # The same rise at the same count, with nothing allowed, fails.
    config(repo, debt: [])
    GitRepo.commit(repo, "no allowance")
    plain = check(repo)
    assert outcome(plain, :debt).status == :fail
    assert Report.exit_status(plain) == 1
    assert plain.lifecycle.raised_allowances == []
  end

  test "above `to` it fails, and says by how much", %{repo: repo} do
    branch(repo, 2, allow_rise: @allow)
    commit_count(repo, 6)

    report = check(repo)
    assert %Outcome{status: :fail, allow_rise: %{applied: false}} = outcome(report, :debt)
    assert Enum.any?(outcome(report, :debt).notes, &(&1 =~ "2 above the 4"))
    assert Report.exit_status(report) == 1
  end

  test "it is not for a rise over the committed baseline, in a plain run or in CI", %{repo: repo} do
    branch(repo, 2, allow_rise: @allow)
    # The code rose; nobody ran `mix debt_ceiling.update`.
    stub(repo, %{debt: %{"lib/a.ex" => 3}})
    GitRepo.commit(repo, "a call")

    for opts <- [[mode: :local], [mode: :check], [mode: :check, base: "main"]] do
      report = run!(repo, opts)
      assert %Outcome{status: :fail, violation: true} = outcome(report, :debt), inspect(opts)
      assert Report.exit_status(report) == 1
    end

    # A plain run writes nothing; the person runs the update, and then the base side decides.
    assert committed(repo, :debt).rows == %{["lib/a.ex"] => 2}
    assert {:ok, %Report{written: [{:debt, 2, 3}]}} = DebtCeiling.Runner.run(repo, mode: :update)
    assert outcome(check(repo), :debt).status == :review
  end

  test "it excuses neither an uncommitted fall, nor a missing baseline, nor an error", %{
    repo: repo
  } do
    branch(repo, 2, allow_rise: @allow)
    stub(repo, %{debt: %{"lib/a.ex" => 3}})
    # The committed file is above the count: a fall nobody wrote down.
    baseline(repo, :debt, %{"lib/a.ex" => 4})
    GitRepo.commit(repo, "fall")

    report = check(repo)
    assert %Outcome{status: :fail, reasons: reasons} = outcome(report, :debt)
    assert :uncommitted_fall in reasons and :rise in reasons
    # The allowance is not why the run passes, as it does not: `applied` is for when it is.
    assert outcome(report, :debt).allow_rise.applied == false

    # A plain run writes nothing for a rise against the base, so the note names the task that does.
    assert Enum.any?(
             outcome(report, :debt).notes,
             &(&1 =~ "run mix debt_ceiling.update and commit")
           )

    File.rm!(Path.join(repo, ".debt_ceiling/debt.txt"))
    GitRepo.commit(repo, "no baseline")
    assert %Outcome{status: :fail, reasons: reasons} = outcome(check(repo), :debt)
    assert :no_baseline in reasons

    stub(repo, %{debt: {:error, "boom"}})
    GitRepo.commit(repo, "broken")
    assert %Outcome{status: :fail, error: "boom"} = outcome(check(repo), :debt)
  end

  test "a run with a base says what an allowance leaves, rise or no rise", %{repo: repo} do
    branch(repo, 2, allow_rise: @allow)

    # Nothing rose: the room is still open to every pull request.
    report = check(repo)

    assert %Outcome{status: :pass, allow_rise: %{applied: false, left: 2}} =
             outcome(report, :debt)

    assert [note] = outcome(report, :debt).notes
    assert note =~ "room for 2 more (base 2, up to 4), open to every pull request"
    assert note =~ "tenant migration, paid back in January"

    # Without a base, the run has nothing to compare with and says nothing of it.
    assert outcome(run!(repo, mode: :check), :debt).notes == []
  end

  # A call moved from one group to another is not a rise of the total, which is what `to:` is for.
  test "a call moved between groups is not excused by an allowance", %{repo: repo} do
    keyed = fn counts ->
      for {{file, group}, n} <- counts, _ <- 1..n//1, do: [file: file, key: [file, group]]
    end

    write = fn counts ->
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: keyed.(counts)}, limit: :infinity))

      rows = Map.new(counts, fn {{file, group}, n} -> {[file, group], n} end)

      GitRepo.write(
        repo,
        ".debt_ceiling/debt.txt",
        DebtCeiling.Baseline.format(%DebtCeiling.Baseline{rule: :debt, rows: rows})
      )
    end

    config(repo, debt: [group_by: 1])
    write.(%{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1})
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")

    config(repo, debt: [group_by: 1, allow_rise: [to: 4, reason: "headroom"]])
    write.(%{{"lib/a.ex", "A"} => 0, {"lib/a.ex", "B"} => 3})
    GitRepo.commit(repo, "move")

    report = check(repo)
    assert %Outcome{status: :fail, total: 3, base_total: 3} = outcome(report, :debt)
    assert outcome(report, :debt).allow_rise.applied == false
    assert Report.exit_status(report) == 1
    assert Enum.any?(outcome(report, :debt).notes, &(&1 =~ "the total did not rise"))
  end

  # Adding it is in the first test: `main` has none there.
  test "raising `to` is listed; lowering it, another reason or removing it is not", %{repo: repo} do
    # `main` allows up to 4.
    config(repo, debt: [allow_rise: [to: 4, reason: "r"]])
    stub(repo, %{debt: %{"lib/a.ex" => 2}})
    baseline(repo, :debt, %{"lib/a.ex" => 2})
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")

    for {opts, listed} <- [
          {[allow_rise: [to: 5, reason: "r"]], [:debt]},
          {[allow_rise: [to: 4, reason: "other reason"]], []},
          {[allow_rise: [to: 3, reason: "r"]], []},
          {[], []}
        ] do
      config(repo, debt: opts)
      GitRepo.commit(repo, "config #{inspect(opts)}")
      assert check(repo).lifecycle.raised_allowances == listed, inspect(opts)
    end
  end

  test "a base at `to` or more says the allowance can be deleted", %{repo: repo} do
    branch(repo, 4, allow_rise: @allow)
    report = check(repo)

    assert %Outcome{status: :pass, notes: [note]} = outcome(report, :debt)
    assert note =~ "allows nothing any more and can be deleted"
  end
end
