defmodule DebtCeiling.Runner.BaseSideTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # Totals, rules and baselines against the base branch; its config has `BaseConfigTest`.

  import ExUnit.CaptureIO

  alias DebtCeiling.{Outcome, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  @no_base_baseline "the base branch configures this rule but has no baseline for it: "
  @no_baseline "no committed baseline: run mix debt_ceiling and commit .debt_ceiling/debt.txt"

  describe "the base side" do
    test "a rule missing on the base is new and does not fail; removed and changed rules are listed",
         %{repo: repo} do
      config(repo, kept: [], changed: [tier: :reviewed], removed: [])
      baseline(repo, :kept, %{"lib/a.ex" => 1})
      baseline(repo, :changed, %{"lib/a.ex" => 1})
      baseline(repo, :removed, %{"lib/a.ex" => 1})
      stub(repo, %{kept: %{"lib/a.ex" => 1}, changed: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, kept: [], changed: [], fresh: [])

      stub(repo, %{
        kept: %{"lib/a.ex" => 1},
        changed: %{"lib/a.ex" => 1},
        fresh: %{"lib/b.ex" => 4}
      })

      baseline(repo, :fresh, %{"lib/b.ex" => 4})
      GitRepo.commit(repo, "feature")

      report = run!(repo, mode: :check, base: "main")

      assert report.lifecycle == %{
               new_rules: [:fresh],
               removed_rules: [:removed],
               changed_rules: [:changed],
               missing_base_baselines: [],
               changed_settings: [],
               raised_allowances: []
             }

      assert %Outcome{status: :pass, base_total: nil, notes: ["new rule: 4"]} =
               outcome(report, :fresh)

      assert %Outcome{status: :pass, base_total: 1} = outcome(report, :kept)
      assert Report.exit_status(report) == 0
      assert report.notes == []
      assert %{ref: "main", mode: :merge_base, behind?: false, commit: commit} = report.base
      assert commit == GitRepo.git(repo, ["rev-parse", "main"])
    end

    test "a rule in the base config without a base baseline is listed apart from new rules", %{
      repo: repo
    } do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      GitRepo.commit(repo, "seed")

      report = run!(repo, mode: :check, base: "main")

      assert report.lifecycle.new_rules == []
      assert report.lifecycle.missing_base_baselines == [:debt]

      assert %Outcome{status: :pass, notes: [@no_base_baseline <> "2"]} =
               outcome(report, :debt)
    end

    test "a ledger or signal rule promoted to a ceiling is a new ceiling, not a missing baseline",
         %{repo: repo} do
      for policy <- [:ledger, :signal] do
        File.rm_rf!(Path.join(repo, ".debt_ceiling"))
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "main-#{policy}"])
        config(repo, debt: [policy: policy])
        stub(repo, %{debt: %{"lib/a.ex" => 2}})
        # A stale file from before the rule was a ledger or signal is not its base baseline.
        baseline(repo, :debt, %{"lib/a.ex" => 1})
        GitRepo.commit(repo, "main")
        GitRepo.branch(repo, "feature-#{policy}")
        config(repo, debt: [])
        baseline(repo, :debt, %{"lib/a.ex" => 2})
        GitRepo.commit(repo, "promote")

        report = run!(repo, mode: :check, base: "main-#{policy}")

        assert report.lifecycle.new_rules == [:debt]
        assert report.lifecycle.missing_base_baselines == []
        assert report.lifecycle.changed_rules == [:debt]

        assert %Outcome{status: :pass, base_total: nil, notes: ["new rule: 2"]} =
                 outcome(report, :debt)
      end
    end

    test "deleting a baseline fails the PR, so the next PR cannot raise the ceiling (C1)", %{
      repo: repo
    } do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "delete")
      File.rm!(Path.join(repo, ".debt_ceiling/debt.txt"))
      GitRepo.commit(repo, "delete the baseline")

      report = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, base_total: 2, notes: notes} = outcome(report, :debt)
      assert @no_baseline in notes
      assert Report.exit_status(report) == 1
    end

    test "after main lowered its ceiling, a merge ref shows no false rise", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "lib/other.ex", "defmodule Other, do: nil\n")
      GitRepo.commit(repo, "feature work")
      GitRepo.checkout(repo, "main")
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      tip = GitRepo.commit(repo, "main pays debt down")
      GitRepo.git(repo, ["checkout", "-q", "--detach", "main"])
      GitRepo.merge_no_ff(repo, "feature")

      report = run!(repo, mode: :check, base: "main")

      assert report.base == %{ref: "main", commit: tip, mode: :merge_ref, behind?: false}
      assert %Outcome{status: :pass, base_total: 2, total: 2} = outcome(report, :debt)
      assert Report.exit_status(report) == 0
    end

    test "a branch behind main compares with the merge base and says so", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      fork = GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.checkout(repo, "main")
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})
      GitRepo.commit(repo, "main pays debt down")
      GitRepo.checkout(repo, "feature")

      report = run!(repo, mode: :check, base: "main")

      assert report.base == %{ref: "main", commit: fork, mode: :merge_base, behind?: true}
      assert report.notes == ["your branch is behind main; totals compare with the merge base"]
      assert %Outcome{status: :pass, base_total: 3} = outcome(report, :debt)
    end

    test "a missing base config is a note; a rule with no base baseline is new", %{repo: repo} do
      GitRepo.write(repo, "README", "hi\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "feature")

      report = run!(repo, mode: :check, base: "main")

      assert report.lifecycle == %{
               new_rules: [:debt],
               removed_rules: [],
               changed_rules: [],
               missing_base_baselines: [],
               changed_settings: [],
               raised_allowances: []
             }

      assert [note] = report.notes

      assert note =~
               ~r/^could not read the base branch's \.debt_ceiling\.exs: .+; rule changes cannot be listed$/
    end

    test "an unreadable base config still compares totals with the base baselines", %{
      repo: repo
    } do
      GitRepo.write(repo, ".debt_ceiling.exs", "raise \"broken config\"")
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 5}})
      baseline(repo, :debt, %{"lib/a.ex" => 5})
      GitRepo.commit(repo, "raise the ceiling")

      {report, stderr} = with_io(:stderr, fn -> run!(repo, mode: :check, base: "main") end)

      assert stderr == ""

      assert report.notes == [
               "could not read the base branch's .debt_ceiling.exs: " <>
                 ".debt_ceiling.exs (base) failed to load: broken config; rule changes cannot be listed"
             ]

      assert report.lifecycle == %{
               new_rules: [],
               removed_rules: [],
               changed_rules: [],
               missing_base_baselines: [],
               changed_settings: [],
               raised_allowances: []
             }

      assert %Outcome{status: :fail, base_total: 1, total: 5, notes: notes} =
               outcome(report, :debt)

      assert "rose from 1 to 5 against the base branch" in notes
      assert Report.exit_status(report) == 1
    end

    test "a rule absent from a readable base config is new even with a stale base baseline", %{
      repo: repo
    } do
      config(repo, other: [], debt: [])

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(rules: [other: [source: StubSource], debt: false])
      )

      baseline(repo, :debt, %{"lib/a.ex" => 1})
      GitRepo.commit(repo, "main disables debt")
      GitRepo.branch(repo, "feature")
      config(repo, other: [], debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 3}})
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      GitRepo.commit(repo, "re-enable debt")

      report = run!(repo, mode: :check, base: "main")

      # :other has no base baseline; :debt has one, but the base config disables the rule.
      assert report.lifecycle.new_rules == [:debt]
      assert report.lifecycle.missing_base_baselines == [:other]

      assert %Outcome{status: :pass, base_total: nil, notes: ["new rule: 3"]} =
               outcome(report, :debt)
    end

    test "a changed top-level paths or exclude changes every rule that inherits it", %{repo: repo} do
      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          paths: ["lib"],
          rules: [inherits: [source: StubSource], own: [source: StubSource, paths: ["src"]]]
        )
      )

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          paths: ["lib", "web"],
          rules: [inherits: [source: StubSource], own: [source: StubSource, paths: ["src"]]]
        )
      )

      GitRepo.commit(repo, "widen paths")
      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits]

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          paths: ["lib"],
          exclude: ["lib/generated"],
          rules: [inherits: [source: StubSource], own: [source: StubSource, paths: ["src"]]]
        )
      )

      GitRepo.commit(repo, "exclude generated code")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits, :own]

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          paths: ["./lib/"],
          rules: [inherits: [source: StubSource], own: [source: StubSource, paths: ["src"]]]
        )
      )

      GitRepo.commit(repo, "same paths, spelt differently")
      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == []
    end

    test "a base baseline git cannot read is a failure at the rule's tier", %{repo: repo} do
      config(repo, hard: [], rev: [tier: :reviewed], adv: [tier: :advisory])

      for rule <- [:hard, :rev, :adv],
          do: GitRepo.write(repo, ".debt_ceiling/#{rule}.txt/oops", "not a baseline\n")

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      File.rm_rf!(Path.join(repo, ".debt_ceiling"))
      for rule <- [:hard, :rev, :adv], do: baseline(repo, rule, %{})
      GitRepo.commit(repo, "fix the files")

      report = run!(repo, mode: :check, base: "main")

      for {rule, status} <- [hard: :fail, rev: :review, adv: :review] do
        assert %Outcome{status: ^status, error: error} = outcome(report, rule)

        assert error =~
                 ~r"the base branch's \.debt_ceiling/#{rule}\.txt at [0-9a-f]{12} could not be read: "

        assert error =~ "not a file"
        assert outcome(report, rule).violation == false
      end

      assert report.notes == []
      assert Report.exit_status(report) == 1
    end

    test "a base baseline that does not parse fails the rule at its tier", %{repo: repo} do
      for {broken, reason} <- [
            {"# rule: hard\n<<<<<<< HEAD\nlib/a.ex\t1\n=======\n>>>>>>> x\n",
             "it has merge conflict markers"},
            {"# rule: hard\n# version: 0\nlib/a.ex\t1\n", "unsupported version"},
            {"lib/a.ex\tzero\n", "count must be a non-negative integer"}
          ] do
        File.rm_rf!(Path.join(repo, ".debt_ceiling"))
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "base-#{:erlang.phash2(broken)}"])
        config(repo, hard: [], rev: [tier: :reviewed], adv: [tier: :advisory])

        for rule <- [:hard, :rev, :adv] do
          GitRepo.write(
            repo,
            ".debt_ceiling/#{rule}.txt",
            String.replace(broken, "# rule: hard", "# rule: #{rule}")
          )
        end

        base = GitRepo.commit(repo, "broken base baselines")
        GitRepo.branch(repo, "feature-#{:erlang.phash2(broken)}")
        stub(repo, %{hard: %{"lib/a.ex" => 5}, rev: %{"lib/a.ex" => 5}, adv: %{"lib/a.ex" => 5}})
        for rule <- [:hard, :rev, :adv], do: baseline(repo, rule, %{"lib/a.ex" => 5})
        GitRepo.commit(repo, "raise to 5")

        report = run!(repo, mode: :check, base: "base-#{:erlang.phash2(broken)}")

        for {rule, status} <- [hard: :fail, rev: :review, adv: :review] do
          assert %Outcome{status: ^status, error: error, base_total: nil} = outcome(report, rule)

          assert error =~
                   "the base branch's .debt_ceiling/#{rule}.txt at #{String.slice(base, 0, 12)} could not be read: "

          assert error =~ reason
        end

        assert report.notes == []
        assert Report.exit_status(report) == 1
      end
    end

    test "the context carries the files changed since the base", %{repo: repo} do
      config(repo, led: [policy: :ledger])
      GitRepo.write(repo, "stub_findings.exs", inspect(%{led: :changed_files}))
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "lib/new.ex", "defmodule New, do: nil\n")
      GitRepo.commit(repo, "feature")

      assert %Outcome{findings: [%{file: "lib/new.ex"}]} =
               outcome(run!(repo, base: "main"), :led)

      assert %Outcome{findings: []} = outcome(run!(repo, []), :led)
    end

    test "locally the changed files include uncommitted and untracked files", %{repo: repo} do
      config(repo, led: [policy: :ledger])
      GitRepo.write(repo, "stub_findings.exs", inspect(%{led: :changed_files}))
      GitRepo.write(repo, ".gitignore", "/ignored/\n")
      GitRepo.write(repo, "lib/edited.ex", "a\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "lib/committed.ex", "b\n")
      GitRepo.commit(repo, "feature")
      GitRepo.write(repo, "lib/edited.ex", "edited\n")
      GitRepo.write(repo, "lib/untracked.ex", "c\n")
      GitRepo.write(repo, "ignored/x.ex", "d\n")

      files =
        run!(repo, base: "main") |> outcome(:led) |> Map.fetch!(:findings) |> Enum.map(& &1.file)

      assert Enum.sort(files) == ["lib/committed.ex", "lib/edited.ex", "lib/untracked.ex"]
    end

    test "on a merge ref the changed files are the PR's commits only", %{repo: repo} do
      config(repo, led: [policy: :ledger])
      GitRepo.write(repo, "stub_findings.exs", inspect(%{led: :changed_files}))
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "lib/committed.ex", "b\n")
      GitRepo.commit(repo, "feature")
      GitRepo.git(repo, ["checkout", "-q", "-b", "merge", "main"])
      GitRepo.merge_no_ff(repo, "feature")
      GitRepo.write(repo, "lib/untracked.ex", "c\n")

      report = run!(repo, base: "main")

      assert report.base.mode == :merge_ref
      assert %Outcome{findings: [%{file: "lib/committed.ex"}]} = outcome(report, :led)
    end

    test "an unknown base ref is an error", %{repo: repo} do
      config(repo, debt: [])
      GitRepo.commit(repo, "main")

      assert {:error, message} = Runner.run(repo, base: "nope")
      assert message =~ "Cannot find the merge base of nope and HEAD"
    end

    test "without a base the report has no base and an empty lifecycle", %{repo: repo} do
      config(repo, debt: [])

      report = run!(repo, [])

      assert report.base == nil

      assert report.lifecycle == %{
               new_rules: [],
               removed_rules: [],
               changed_rules: [],
               missing_base_baselines: [],
               changed_settings: [],
               raised_allowances: []
             }

      assert report.notes == []
    end
  end
end
