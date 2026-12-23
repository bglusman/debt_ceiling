defmodule DebtCeiling.Runner.ModesTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # What a local run, `--check` and an update write, and what they make of the baseline they find.

  import ExUnit.CaptureIO

  alias DebtCeiling.{Baseline, Outcome, Report}
  alias DebtCeiling.Test.GitRepo

  @conflict ".debt_ceiling/debt.txt has merge conflict markers; run mix debt_ceiling.update"
  @fall "uncommitted fall: run mix debt_ceiling and commit .debt_ceiling/debt.txt (changed: lib/a.ex: 3 -> 2)"
  @no_baseline "no committed baseline: run mix debt_ceiling and commit .debt_ceiling/debt.txt"

  describe "local mode" do
    test "seeds a missing baseline and records it in written", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 2, "lib/b.ex" => 1}})

      report = run!(repo, mode: :local)

      assert report.mode == :local
      assert report.written == [{:debt, nil, 3}]
      assert %Outcome{status: :pass, total: 3} = outcome(report, :debt)
      assert committed(repo, :debt).rows == %{["lib/a.ex"] => 2, ["lib/b.ex"] => 1}
      assert Report.exit_status(report) == 0
    end

    test "lowers a fallen total and prints nothing", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      {{report, stdout}, stderr} = with_io(:stderr, fn -> with_io(fn -> run!(repo, []) end) end)

      assert stdout == ""
      assert stderr == ""
      assert report.written == [{:debt, 3, 2}]
      assert Baseline.total(committed(repo, :debt)) == 2
      assert %Outcome{status: :pass, baseline_total: 3, total: 2} = outcome(report, :debt)
    end

    test "refuses to write a rise, and the hard rule fails", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 2, "lib/b.ex" => 1}})

      report = run!(repo, mode: :local)

      assert report.written == []
      assert baseline_text(repo, :debt) == before
      assert %Outcome{status: :fail, total: 3, baseline_total: 2} = outcome(report, :debt)
      assert Report.exit_status(report) == 1
    end

    test "with --base, a rise against the base seeds no missing baseline", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      File.rm!(Path.join(repo, ".debt_ceiling/debt.txt"))
      stub(repo, %{debt: %{"lib/a.ex" => 3, "lib/b.ex" => 2}})

      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        report = run!(repo, mode: :local, base: "main")

        assert report.written == []
        assert Baseline.read(repo, :debt) == :missing
        assert %Outcome{violation: true, total: 5, base_total: 3} = outcome(report, :debt)
      end

      # Without --base nothing is known of the base, so the count seeds the file; CI's --base still
      # compares it with the base's 3.
      config(repo, debt: [])
      assert %Outcome{status: :pass} = outcome(run!(repo, mode: :local), :debt)
      assert Baseline.total(committed(repo, :debt)) == 5
    end

    test "with --base, a committed baseline above the base is not rewritten while the rule rises",
         %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      baseline(repo, :debt, %{"lib/a.ex" => 10})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 2, "lib/b.ex" => 3}})

      report = run!(repo, mode: :local, base: "main")

      assert report.written == []
      assert baseline_text(repo, :debt) == before

      assert %Outcome{status: :fail, violation: true, total: 5, base_total: 3} =
               outcome(report, :debt)

      # At or below the base, the fall is written.
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      assert run!(repo, mode: :local, base: "main").written == [{:debt, 10, 2}]
    end

    test "with --base, a base baseline that cannot be read seeds no missing baseline", %{
      repo: repo
    } do
      config(repo, debt: [])
      GitRepo.write(repo, ".debt_ceiling/debt.txt", "lib/a.ex\tzero\n")
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      File.rm!(Path.join(repo, ".debt_ceiling/debt.txt"))
      stub(repo, %{debt: %{"lib/a.ex" => 5}})

      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        report = run!(repo, mode: :local, base: "main")

        assert report.written == []
        assert Baseline.read(repo, :debt) == :missing
        assert %Outcome{violation: false, error: error, base_total: nil} = outcome(report, :debt)
        assert error =~ "the base branch's .debt_ceiling/debt.txt at "
      end
    end

    test "a failing source seeds no missing baseline, whatever the tier", %{repo: repo} do
      stub(repo, %{debt: {:error, "lib/a.ex:3: syntax error"}})

      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        report = run!(repo, mode: :local)

        assert report.written == []
        assert Baseline.read(repo, :debt) == :missing
        assert %Outcome{error: "lib/a.ex:3: syntax error"} = outcome(report, :debt)
      end
    end

    test "rewrites rows that moved without changing the total", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 1, "lib/b.ex" => 1}})

      report = run!(repo, mode: :local)

      assert report.written == [{:debt, 2, 2}]
      assert committed(repo, :debt).rows == %{["lib/a.ex"] => 1, ["lib/b.ex"] => 1}
      assert Report.exit_status(report) == 0
    end

    test "leaves an up-to-date baseline alone", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert run!(repo, mode: :local).written == []
    end

    test "rows for a deleted file vanish and the total falls (Review Focus 4)", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2, "lib/gone.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :local)

      assert report.written == [{:debt, 5, 2}]
      assert committed(repo, :debt).rows == %{["lib/a.ex"] => 2}
      refute baseline_text(repo, :debt) =~ "gone"
    end

    test "a rule at zero keeps a header-only baseline", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{})

      assert run!(repo, mode: :local).written == [{:debt, 1, 0}]
      assert baseline_text(repo, :debt) == "# rule: debt\n# version: 1\n"
    end
  end

  describe "check mode" do
    test "writes nothing and exits 1 on an uncommitted fall", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :check)

      assert report.written == []
      assert baseline_text(repo, :debt) == before

      assert %Outcome{status: :fail, notes: notes, reasons: [:uncommitted_fall]} =
               outcome(report, :debt)

      assert @fall in notes
      assert Report.exit_status(report) == 1
    end

    test "an uncommitted fall exits 1 even for an advisory rule", %{repo: repo} do
      config(repo, debt: [tier: :advisory])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert Report.exit_status(run!(repo, mode: :check)) == 1
    end

    test "stale rows with an equal total fail, whatever the tier, and a local run writes them", %{
      repo: repo
    } do
      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        baseline(repo, :debt, %{"lib/a.ex" => 2})
        before = baseline_text(repo, :debt)
        stub(repo, %{debt: %{"lib/a.ex" => 1, "lib/b.ex" => 1}})

        report = run!(repo, mode: :check)

        assert report.written == []
        assert baseline_text(repo, :debt) == before

        assert %Outcome{
                 status: :fail,
                 violation: false,
                 notes: [note],
                 reasons: [:stale_baseline]
               } =
                 outcome(report, :debt)

        assert note ==
                 "the committed file differs from the counts at the same total: run mix debt_ceiling " <>
                   "and commit .debt_ceiling/debt.txt (changed: lib/a.ex: 2 -> 1, lib/b.ex: 0 -> 1)"

        assert Report.exit_status(report) == 1

        assert run!(repo, mode: :local).written == [{:debt, 2, 2}]
        assert Report.exit_status(run!(repo, mode: :check)) == 0
      end
    end

    test "names ten changed rows and counts the rest", %{repo: repo} do
      config(repo, debt: [])
      files = for n <- 1..13, do: "lib/f#{String.pad_leading("#{n}", 2, "0")}.ex"
      baseline(repo, :debt, Map.new(files, &{&1, 2}))
      stub(repo, %{debt: Map.new(files, &{&1, 1})})

      assert %Outcome{notes: [note]} = outcome(run!(repo, mode: :check), :debt)
      assert note =~ "(changed: lib/f01.ex: 2 -> 1, "
      assert note =~ "lib/f10.ex: 2 -> 1 and 3 more)"
      refute note =~ "lib/f11.ex"
    end

    test "a reviewed rule's rise over the committed file fails, with the file's next step", %{
      repo: repo
    } do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :check)

      assert report.written == []
      assert baseline_text(repo, :debt) == before

      assert %Outcome{status: :fail, violation: true, notes: notes, reasons: reasons} =
               outcome(report, :debt)

      assert reasons == [:rise, :uncommitted_rise]

      assert ("uncommitted rise: run mix debt_ceiling.update and commit .debt_ceiling/debt.txt " <>
                "(changed: lib/a.ex: 1 -> 2)") in notes

      assert Report.exit_status(report) == 1
    end

    test "once the rise is committed, a reviewed rule against the base stays a review", %{
      repo: repo
    } do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      baseline(repo, :debt, %{"lib/a.ex" => 2})

      report = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :review, reasons: [:rise]} = outcome(report, :debt)
      assert Report.exit_status(report) == 0
    end

    test "two branches that each commit a rise merge into a file that is the count
         (rows that are not next to each other)",
         %{repo: repo} do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 1, "lib/b.ex" => 1, "lib/c.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1, "lib/b.ex" => 1, "lib/c.ex" => 1}})
      GitRepo.commit(repo, "main")

      GitRepo.branch(repo, "one")
      baseline(repo, :debt, %{"lib/a.ex" => 2, "lib/b.ex" => 1, "lib/c.ex" => 1})
      GitRepo.commit(repo, "one")
      GitRepo.checkout(repo, "main")
      GitRepo.branch(repo, "two")
      baseline(repo, :debt, %{"lib/a.ex" => 1, "lib/b.ex" => 1, "lib/c.ex" => 2})
      GitRepo.commit(repo, "two")
      GitRepo.checkout(repo, "one")
      GitRepo.merge_no_ff(repo, "two")

      stub(repo, %{debt: %{"lib/a.ex" => 2, "lib/b.ex" => 1, "lib/c.ex" => 2}})

      assert Report.exit_status(run!(repo, mode: :check)) == 0
    end

    test "two branches that make the same edit to a row merge clean into a file that is not the count",
         %{repo: repo} do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")

      for branch <- ["one", "two"] do
        GitRepo.checkout(repo, "main")
        GitRepo.branch(repo, branch)
        baseline(repo, :debt, %{"lib/a.ex" => 2})
        GitRepo.commit(repo, branch)
      end

      GitRepo.merge_no_ff(repo, "one")

      # Both added one call in a.ex: git sees one identical change, the count is 3.
      stub(repo, %{debt: %{"lib/a.ex" => 3}})

      report = run!(repo, mode: :check)
      assert %Outcome{status: :fail, reasons: [:rise, :uncommitted_rise]} = outcome(report, :debt)

      # `mix debt_ceiling.update` and a commit put it right.
      run!(repo, mode: :update)
      assert Report.exit_status(run!(repo, mode: :check)) == 0
    end

    test "an advisory rule's rise over the committed file still passes", %{repo: repo} do
      config(repo, debt: [tier: :advisory])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert %Outcome{status: :pass, reasons: [:rise]} = outcome(run!(repo, mode: :check), :debt)
    end

    test "a local run says what to do about a reviewed rule's rise, and writes nothing", %{
      repo: repo
    } do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :local)

      assert report.written == []

      assert %Outcome{status: :review, notes: notes, reasons: [:rise]} = outcome(report, :debt)

      assert Enum.any?(
               notes,
               &(&1 =~ "run mix debt_ceiling.update and commit .debt_ceiling/debt.txt")
             )

      assert Report.exit_status(report) == 0
    end

    test "does not seed a missing baseline, and fails it whatever the tier", %{repo: repo} do
      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        stub(repo, %{debt: %{"lib/a.ex" => 1}})

        report = run!(repo, mode: :check)

        assert report.written == []
        refute File.exists?(Path.join(repo, ".debt_ceiling/debt.txt"))

        assert %Outcome{status: :fail, violation: false, notes: notes, reasons: [:no_baseline]} =
                 outcome(report, :debt)

        assert @no_baseline in notes
        assert Report.exit_status(report) == 1
      end
    end

    test "a local run that writes the missing baseline does not also note it is missing", %{
      repo: repo
    } do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})

      assert %Outcome{notes: notes} = outcome(run!(repo, mode: :local), :debt)
      refute "no baseline yet" in notes
    end

    test "a missing baseline notes it once, without \"no baseline yet\"", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})

      assert %Outcome{notes: notes} = outcome(run!(repo, mode: :check), :debt)
      assert notes == [@no_baseline]
    end

    test "a missing baseline fails whatever the tier even when the source fails", %{repo: repo} do
      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        stub(repo, %{debt: {:error, "lib/a.ex:3: syntax error"}})

        report = run!(repo, mode: :check)

        assert %Outcome{
                 status: :fail,
                 error: "lib/a.ex:3: syntax error",
                 notes: notes,
                 reasons: [:no_baseline, :error]
               } = outcome(report, :debt)

        assert @no_baseline in notes
        assert Report.exit_status(report) == 1
      end
    end

    test "a key the baseline format cannot hold fails the rule, as a local write would",
         %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: [[file: "lib/has\ttab.ex"]]}))

      assert %Outcome{status: :fail, error: error, total: 1} =
               outcome(run!(repo, mode: :check), :debt)

      assert error =~ ~s(baseline for rule debt: key ["lib/has\\ttab.ex"] contains a tab)

      assert %Outcome{status: :fail, error: ^error, reasons: [:error]} =
               outcome(run!(repo, mode: :local), :debt)
    end

    test "a rise fails", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert %Outcome{status: :fail} = outcome(run!(repo, mode: :check), :debt)
    end
  end

  describe "update mode" do
    test "writes a rise; a run against the base then fails the hard rule", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      stub(repo, %{debt: %{"lib/a.ex" => 3}})

      update = run!(repo, mode: :update)

      assert update.written == [{:debt, 2, 3}]
      assert %Outcome{status: :pass, baseline_total: 3} = outcome(update, :debt)
      assert Report.exit_status(update) == 0
      assert Baseline.total(committed(repo, :debt)) == 3
      GitRepo.commit(repo, "raise the ceiling")

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode, base: "main")

        assert %Outcome{status: :fail, base_total: 2, total: 3, notes: notes} =
                 outcome(report, :debt)

        assert "rose from 2 to 3 against the base branch" in notes
        assert Report.exit_status(report) == 1
      end
    end

    test "--base reports the rise it writes", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      stub(repo, %{debt: %{"lib/a.ex" => 3}})

      report = run!(repo, mode: :update, base: "main")

      assert report.written == [{:debt, 2, 3}]

      assert %Outcome{status: :fail, base_total: 2, rose: [{["lib/a.ex"], 2, 3}]} =
               outcome(report, :debt)
    end

    test "a reviewed rule's written rise is :review against the base", %{repo: repo} do
      config(repo, debt: [tier: :reviewed])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      stub(repo, %{debt: %{"lib/a.ex" => 3}})

      report = run!(repo, mode: :update, base: "main")

      assert %Outcome{status: :review} = outcome(report, :debt)
      assert Report.exit_status(report) == 0
    end

    test "writes nothing when the rows already match", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert run!(repo, mode: :update).written == []
    end

    test "overwrites an unparsable baseline", %{repo: repo} do
      config(repo, debt: [])

      GitRepo.write(
        repo,
        ".debt_ceiling/debt.txt",
        "# rule: debt\n# version: 1\nlib/a.ex\tmany\n"
      )

      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert run!(repo, mode: :update).written == [{:debt, nil, 2}]
      assert Baseline.total(committed(repo, :debt)) == 2
    end
  end

  describe "a conflicted baseline (Review Focus 2)" do
    test "fails local and check, naming the file and the fix; update replaces it", %{repo: repo} do
      config(repo, debt: [tier: :advisory])
      conflict_markers(repo, :debt)
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      for mode <- [:local, :check] do
        report = run!(repo, mode: mode)
        assert %Outcome{status: :fail, error: @conflict} = outcome(report, :debt)
        assert report.written == []
        assert Report.exit_status(report) == 1
        assert baseline_text(repo, :debt) == before
      end

      update = run!(repo, mode: :update)
      assert update.written == [{:debt, nil, 2}]
      assert %Outcome{status: :pass, error: nil} = outcome(update, :debt)
      assert committed(repo, :debt).rows == %{["lib/a.ex"] => 2}
      assert Report.exit_status(run!(repo, mode: :check)) == 0
    end

    test "stays a failure under update when the source fails", %{repo: repo} do
      config(repo, debt: [tier: :advisory])
      conflict_markers(repo, :debt)
      stub(repo, %{debt: {:error, "boom"}})

      report = run!(repo, mode: :update)

      assert %Outcome{status: :fail, error: "boom", notes: [@conflict]} = outcome(report, :debt)
      assert report.written == []
      assert Report.exit_status(report) == 1
    end

    test "an unparsable baseline stays a failure under update when the source fails", %{
      repo: repo
    } do
      config(repo, debt: [tier: :advisory])
      GitRepo.write(repo, ".debt_ceiling/debt.txt", "# rule: other\n")
      stub(repo, %{debt: {:error, "boom"}})

      report = run!(repo, mode: :update)

      assert %Outcome{status: :fail, error: "boom", notes: [note]} = outcome(report, :debt)

      assert note ==
               ".debt_ceiling/debt.txt: line 1: header names rule \"other\", expected \"debt\"; run mix debt_ceiling.update to write it again"

      assert report.written == []
      assert Report.exit_status(report) == 1
    end

    test "a broken baseline keeps the source's failure in the notes under local and check", %{
      repo: repo
    } do
      config(repo, debt: [])
      stub(repo, %{debt: {:error, "boom"}})

      for {write_broken, error} <- [
            {fn -> conflict_markers(repo, :debt) end, @conflict},
            {fn -> GitRepo.write(repo, ".debt_ceiling/debt.txt", "x\n") end,
             ".debt_ceiling/debt.txt: line 1: expected key columns and a count separated by tabs, got \"x\"; run mix debt_ceiling.update to write it again"}
          ],
          mode <- [:local, :check] do
        write_broken.()

        assert %Outcome{status: :fail, error: ^error, notes: ["the source also failed: boom"]} =
                 outcome(run!(repo, mode: mode), :debt)
      end
    end

    test "an unparsable baseline fails local and check with its relative path", %{repo: repo} do
      config(repo, debt: [])
      GitRepo.write(repo, ".debt_ceiling/debt.txt", "# rule: other\n")
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      for mode <- [:local, :check] do
        assert %Outcome{status: :fail, error: error} = outcome(run!(repo, mode: mode), :debt)

        assert error ==
                 ".debt_ceiling/debt.txt: line 1: header names rule \"other\", expected \"debt\"; run mix debt_ceiling.update to write it again"
      end
    end
  end
end
