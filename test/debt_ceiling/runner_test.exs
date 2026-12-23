defmodule DebtCeiling.RunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias DebtCeiling.{Baseline, Outcome, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  @conflict ".debt_ceiling/debt.txt has merge conflict markers; run mix debt_ceiling.update"
  @no_base_baseline "the base branch configures this rule but has no baseline for it: "

  defmodule Probe do
    @moduledoc false
    def v, do: :head
  end

  defmodule FilesSource do
    @moduledoc false
    # One finding per file the runner gives it; `glob:` is its file_glob/1 (absent: no callback).
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :files
    @impl true
    def default_policy, do: :signal
    @impl true
    def option_keys, do: [:glob]
    @impl true
    def file_glob(opts), do: Keyword.fetch!(opts, :glob)

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       Enum.map(
         ctx.files,
         &DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :f, file: &1, message: "f")
       )}
    end
  end

  defmodule DefaultFilesSource do
    @moduledoc false
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :default_files
    @impl true
    def default_policy, do: :signal

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       Enum.map(
         ctx.files,
         &DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :f, file: &1, message: "f")
       )}
    end
  end

  @fall "uncommitted fall: run mix debt_ceiling and commit .debt_ceiling/debt.txt"
  @no_baseline "no committed baseline: run mix debt_ceiling and commit .debt_ceiling/debt.txt"

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    %{repo: repo}
  end

  # Writes `.debt_ceiling.exs` with these rules (each a keyword list; the source defaults to the stub).
  defp config(repo, rules) do
    rules =
      Enum.map(rules, fn {name, spec} -> {name, Keyword.put_new(spec, :source, StubSource)} end)

    GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))
  end

  # Writes the stub's findings: `%{rule => %{file => count}}`, or a rule mapped to `{:error, msg}`.
  defp stub(repo, by_rule) do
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

  defp baseline(repo, rule, rows) do
    rows = Map.new(rows, fn {file, n} -> {[file], n} end)

    GitRepo.write(
      repo,
      ".debt_ceiling/#{rule}.txt",
      Baseline.format(%Baseline{rule: rule, rows: rows})
    )
  end

  defp baseline_text(repo, rule), do: File.read!(Path.join(repo, ".debt_ceiling/#{rule}.txt"))

  defp committed(repo, rule) do
    {:ok, b} = Baseline.read(repo, rule)
    b
  end

  defp run!(repo, opts) do
    assert {:ok, %Report{} = report} = Runner.run(repo, opts)
    report
  end

  defp outcome(%Report{outcomes: outcomes}, rule), do: Enum.find(outcomes, &(&1.rule == rule))

  defp conflict_markers(repo, rule) do
    GitRepo.write(
      repo,
      ".debt_ceiling/#{rule}.txt",
      "# rule: #{rule}\n# version: 1\n<<<<<<< HEAD\nlib/a.ex\t1\n=======\nlib/a.ex\t2\n>>>>>>> other\n"
    )
  end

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
      assert %Outcome{status: :fail, notes: notes} = outcome(report, :debt)
      assert @fall in notes
      assert Report.exit_status(report) == 1
    end

    test "an uncommitted fall exits 1 even for an advisory rule", %{repo: repo} do
      config(repo, debt: [tier: :advisory])
      baseline(repo, :debt, %{"lib/a.ex" => 3})
      stub(repo, %{debt: %{"lib/a.ex" => 2}})

      assert Report.exit_status(run!(repo, mode: :check)) == 1
    end

    test "stale rows with an equal total exit 0", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: %{"lib/a.ex" => 1, "lib/b.ex" => 1}})

      report = run!(repo, mode: :check)

      assert report.written == []
      assert baseline_text(repo, :debt) == before
      assert %Outcome{status: :pass, notes: []} = outcome(report, :debt)
      assert Report.exit_status(report) == 0
    end

    test "does not seed a missing baseline, and fails it whatever the tier", %{repo: repo} do
      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, debt: [tier: tier])
        stub(repo, %{debt: %{"lib/a.ex" => 1}})

        report = run!(repo, mode: :check)

        assert report.written == []
        refute File.exists?(Path.join(repo, ".debt_ceiling/debt.txt"))
        assert %Outcome{status: :fail, violation: false, notes: notes} = outcome(report, :debt)
        assert @no_baseline in notes
        assert Report.exit_status(report) == 1
      end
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

        assert %Outcome{status: :fail, error: "lib/a.ex:3: syntax error", notes: notes} =
                 outcome(report, :debt)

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

      assert %Outcome{status: :fail, error: ^error} = outcome(run!(repo, mode: :local), :debt)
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
               ".debt_ceiling/debt.txt: line 1: header names rule \"other\", expected \"debt\""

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
             ".debt_ceiling/debt.txt: line 1: expected key columns and a count separated by tabs, got \"x\""}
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
                 ".debt_ceiling/debt.txt: line 1: header names rule \"other\", expected \"debt\""
      end
    end
  end

  describe "a failing source" do
    test "is :fail for a hard rule with the error text, and nothing is written", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: {:error, "lib/a.ex:3: syntax error"}})

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)

        assert %Outcome{status: :fail, error: "lib/a.ex:3: syntax error", total: nil} =
                 outcome(report, :debt)

        assert report.written == []
        assert baseline_text(repo, :debt) == before
      end
    end

    test "is :review for a reviewed rule and for an advisory one", %{repo: repo} do
      config(repo, rev: [tier: :reviewed], adv: [tier: :advisory])
      stub(repo, %{rev: {:error, "bad"}, adv: {:error, "bad"}})

      report = run!(repo, mode: :local)

      assert %Outcome{status: :review, error: "bad"} = outcome(report, :rev)
      assert %Outcome{status: :review, error: "bad", violation: false} = outcome(report, :adv)
      assert report.written == []
      assert Report.exit_status(report) == 0
    end

    test "a source that raises or returns garbage fails with a message", %{repo: repo} do
      GitRepo.write(repo, "stub_findings.exs", "raise \"exploded\"")
      config(repo, debt: [])

      assert %Outcome{status: :fail, error: error} = outcome(run!(repo, []), :debt)
      assert error =~ "DebtCeiling.Test.StubSource.findings/2 raised"
      assert error =~ "exploded"
    end

    test "a malformed return from a source fails with a message saying what came back", %{
      repo: repo
    } do
      config(repo, debt: [])

      for {raw, error} <- [
            {{:ok, [:not_a_finding]},
             "DebtCeiling.Test.StubSource.findings/2 returned something other than findings"},
            {{:ok,
              [
                DebtCeiling.Finding.new(
                  rule: :debt,
                  kind: :k,
                  file: "lib/a.ex",
                  message: "m",
                  line: {1, 2}
                )
              ]},
             "DebtCeiling.Test.StubSource.findings/2 returned a finding whose line is not a number: {1, 2}"},
            {{:error, :enoent}, ":enoent"},
            {{:ok, [], [:note]},
             "DebtCeiling.Test.StubSource.findings/2 returned notes that are not a list of strings: [:note]"},
            {{:ok, [], ["a" | "b"]},
             "DebtCeiling.Test.StubSource.findings/2 returned notes that are not a list of strings: [\"a\" | \"b\"]"},
            {:nonsense,
             "DebtCeiling.Test.StubSource.findings/2 returned :nonsense; expected {:ok, findings}, {:ok, findings, notes} or {:error, message}"}
          ] do
        GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: {:raw, raw}}))
        assert %Outcome{status: :fail, error: ^error} = outcome(run!(repo, []), :debt)
      end
    end

    test "a project that does not compile fails the rule whatever its tier", %{repo: repo} do
      config(repo, adv: [tier: :advisory], rev: [tier: :reviewed], sig: [policy: :signal])
      raw = {:raw, {:error, {:not_compiled, "no compile"}}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{adv: raw, rev: raw, sig: raw}))

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)
        assert report.written == []

        for rule <- [:adv, :rev, :sig] do
          assert %Outcome{status: :fail, error: "no compile", violation: false} =
                   outcome(report, rule)
        end
      end
    end

    test "a source's notes are the outcome's last\
, whatever the policy, HEAD's only",
         %{
           repo: repo
         } do
      config(repo, debt: [], led: [policy: :ledger], sig: [policy: :signal])
      raw = {:raw, {:ok, [], ["at the base"]}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: raw, led: raw, sig: raw}))
      base = GitRepo.commit(repo, "base")
      raw = {:raw, {:ok, [], ["one", "two"]}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: raw, led: raw, sig: raw}))

      report = run!(repo, base: base)

      for rule <- [:debt, :led, :sig] do
        assert %Outcome{status: status, notes: notes} = outcome(report, rule)
        assert status == :pass
        assert Enum.take(notes, -2) == ["one", "two"]
        refute "at the base" in notes
      end
    end
  end

  describe "finding keys" do
    test "a key that is not a non-empty list of strings fails the rule, not the run", %{
      repo: repo
    } do
      config(repo, debt: [], led: [policy: :ledger], sig: [policy: :signal])

      for key <- [[:atom], "lib/a.ex", [], [1], ["a" | "b"]] do
        findings = [[file: "lib/a.ex", key: key]]

        GitRepo.write(
          repo,
          "stub_findings.exs",
          inspect(%{debt: findings, led: findings, sig: findings})
        )

        report = run!(repo, mode: :check)

        for rule <- [:debt, :led, :sig] do
          assert %Outcome{error: error} = outcome(report, rule)

          assert error ==
                   "DebtCeiling.Test.StubSource.findings/2 returned a finding whose key is not " <>
                     "a non-empty list of strings: #{inspect(key)}"
        end
      end
    end
  end

  describe "configured paths" do
    defp config_with_paths(repo, top, rules) do
      rules =
        Enum.map(rules, fn {name, spec} -> {name, Keyword.put_new(spec, :source, StubSource)} end)

      GitRepo.write(repo, ".debt_ceiling.exs", inspect(top ++ [rules: rules], limit: :infinity))
    end

    test "a configured path that does not exist fails the rule at its tier, writing nothing", %{
      repo: repo
    } do
      GitRepo.write(repo, "lib/a.ex", "")

      config_with_paths(repo, [paths: ["lib", "lib/typo"]],
        hard: [],
        rev: [tier: :reviewed],
        adv: [tier: :advisory],
        led: [policy: :ledger, tier: :hard],
        sig: [policy: :signal, tier: :hard]
      )

      baseline(repo, :hard, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :hard)
      stub(repo, %{hard: %{"lib/a.ex" => 1}})

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)
        error = "configured path lib/typo does not exist"

        assert %Outcome{status: :fail, error: ^error, total: nil} = outcome(report, :hard)
        # No committed baseline for these two, which --check fails whatever the tier.
        status = if mode == :check, do: :fail, else: :review

        assert %Outcome{status: ^status, error: ^error} = outcome(report, :rev)
        assert %Outcome{status: ^status, error: ^error} = outcome(report, :adv)
        assert %Outcome{status: :fail, error: ^error} = outcome(report, :led)
        assert %Outcome{status: :fail, error: ^error} = outcome(report, :sig)
        assert report.written == []
        assert baseline_text(repo, :hard) == before
      end
    end

    test "a rule's own missing path fails it; several are named together", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "")
      config_with_paths(repo, [], own: [paths: ["src", "./lib/", "test/x.ex"]], other: [])
      baseline(repo, :other, %{})

      report = run!(repo, mode: :check)

      assert %Outcome{status: :fail, error: "configured paths src, test/x.ex do not exist"} =
               outcome(report, :own)

      assert %Outcome{status: :pass, error: nil} = outcome(report, :other)
    end

    test "the default paths may be missing", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{})

      assert %Outcome{status: :pass, error: nil, total: 0} =
               outcome(run!(repo, mode: :check), :debt)
    end

    test "a branch that deletes a configured directory still gets a report against its base", %{
      repo: repo
    } do
      GitRepo.write(repo, "lib/legacy/a.ex", "")
      config_with_paths(repo, [paths: ["lib/legacy"]], debt: [])
      baseline(repo, :debt, %{"lib/legacy/a.ex" => 1})
      stub(repo, %{debt: %{"lib/legacy/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      File.rm_rf!(Path.join(repo, "lib/legacy"))
      stub(repo, %{debt: %{}})
      GitRepo.commit(repo, "delete legacy")

      report = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, error: "configured path lib/legacy does not exist"} =
               outcome(report, :debt)
    end
  end

  describe "ledger and signal rules" do
    test "a ledger rule reports every finding with no base to compare with", %{repo: repo} do
      config(repo, led: [policy: :ledger])
      stub(repo, %{led: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :local)

      assert %Outcome{
               status: :pass,
               policy: :ledger,
               total: 2,
               notes: ["no base to compare with"]
             } =
               outcome(report, :led)

      assert report.written == []
      refute File.exists?(Path.join(repo, ".debt_ceiling/led.txt"))
    end

    test "a signal rule counts violating findings", %{repo: repo} do
      config(repo, sig: [policy: :signal, tier: :hard])

      GitRepo.write(
        repo,
        "stub_findings.exs",
        inspect(%{sig: [[file: "lib/a.ex", data: %{violation: true}], [file: "lib/b.ex"]]})
      )

      assert %Outcome{status: :fail, total: 1} = outcome(run!(repo, []), :sig)
    end
  end

  describe "the files a source reads" do
    test "are selected with its file_glob/1, or Elixir source without one", %{repo: repo} do
      for f <- ["lib/a.ex", "lib/b.exs", "lib/c.sql", "lib/d/e.sql", "priv/f.sql"],
          do: GitRepo.write(repo, f, "x\n")

      config(repo,
        sql: [source: FilesSource, glob: "**/*.sql", exclude: ["lib/d"]],
        ex: [source: DefaultFilesSource]
      )

      report = run!(repo, [])
      assert Enum.map(outcome(report, :sql).findings, & &1.file) == ["lib/c.sql"]
      assert Enum.map(outcome(report, :ex).findings, & &1.file) == ["lib/a.ex", "lib/b.exs"]
    end

    test "a regex rule's glob: selects its files under the rule's paths", %{repo: repo} do
      for f <- ["lib/a.ex", "lib/b.sql", "priv/c.sql"], do: GitRepo.write(repo, f, "TODO\n")

      config(repo,
        todo: [source: :regex, regex: "TODO", glob: "**/*.sql", paths: ["lib", "priv"]]
      )

      report = run!(repo, mode: :check)
      assert Enum.map(outcome(report, :todo).findings, & &1.file) == ["lib/b.sql", "priv/c.sql"]
    end

    test "a file_glob/1 that is not a valid glob, or raises, fails the rule", %{repo: repo} do
      for glob <- ["{a", :not_a_string] do
        config(repo, bad: [source: FilesSource, glob: glob, tier: :hard])

        assert %Outcome{status: :fail, error: msg} = outcome(run!(repo, []), :bad)
        assert msg =~ "DebtCeiling.RunnerTest.FilesSource.file_glob/1 returned #{inspect(glob)}"
      end

      config(repo, bad: [source: FilesSource, tier: :hard])
      assert %Outcome{status: :fail, error: msg} = outcome(run!(repo, []), :bad)
      assert msg =~ "DebtCeiling.RunnerTest.FilesSource.file_glob/1 raised"
    end
  end

  describe "fingerprints" do
    test "every finding a source returns carries one, whatever the policy; a given one is kept",
         %{repo: repo} do
      findings = [
        [file: "lib/a.ex"],
        [file: "lib/a.ex"],
        [file: "lib/b.ex", fingerprint: "given"]
      ]

      config(repo, ceil: [], sig: [policy: :signal])
      GitRepo.write(repo, "stub_findings.exs", inspect(%{ceil: findings, sig: findings}))

      report = run!(repo, mode: :check)

      for rule <- [:ceil, :sig] do
        fps = Enum.map(outcome(report, rule).findings, & &1.fingerprint)
        assert [a1, a2, "given"] = fps
        assert a1 =~ ~r/\A[0-9a-f]{64}\z/ and a2 =~ ~r/\A[0-9a-f]{64}\z/
        refute a1 == a2
      end
    end
  end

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
               missing_base_baselines: []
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
               missing_base_baselines: []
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
               missing_base_baselines: []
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

    test "a base config that defines a module is not evaluated", %{repo: repo} do
      probe = "DebtCeiling.RunnerTest.Probe"
      body = "quote(do: def(v, do: :base))"

      definitions = [
        "defmodule #{probe} do\n  def v, do: :base\nend",
        "if true do\n  defmodule #{probe} do\n    def v, do: :base\n  end\nend",
        "Kernel.defmodule #{probe} do\n  def v, do: :base\nend",
        "Elixir.Kernel.defmodule(#{probe}, do: def(v, do: :base))",
        ":\"Elixir.Kernel\".defmodule(#{probe}, do: def(v, do: :base))",
        "Module.create(#{probe}, #{body}, __ENV__)",
        "Elixir.Module.create(#{probe}, #{body}, __ENV__)",
        ":\"Elixir.Module\".create(#{probe}, #{body}, __ENV__)"
      ]

      for {definition, n} <- Enum.with_index(definitions) do
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "base-#{n}"])

        GitRepo.write(
          repo,
          ".debt_ceiling.exs",
          definition <> "\n[rules: [debt: [source: DebtCeiling.Test.StubSource]]]\n"
        )

        baseline(repo, :debt, %{"lib/a.ex" => 1})
        GitRepo.commit(repo, "base defines a module")
        GitRepo.branch(repo, "feature-#{n}")
        config(repo, debt: [])
        stub(repo, %{debt: %{"lib/a.ex" => 2}})
        baseline(repo, :debt, %{"lib/a.ex" => 2})
        GitRepo.commit(repo, "raise")

        report = run!(repo, mode: :check, base: "base-#{n}")

        assert DebtCeiling.RunnerTest.Probe.v() == :head, "evaluated: #{definition}"

        assert report.notes == [
                 "could not read the base branch's .debt_ceiling.exs: it defines a module, " <>
                   "which would replace this checkout's code, so it is not evaluated; " <>
                   "rule changes cannot be listed"
               ]

        assert report.lifecycle == %{
                 new_rules: [],
                 removed_rules: [],
                 changed_rules: [],
                 missing_base_baselines: []
               }

        assert %Outcome{status: :fail, base_total: 1} = outcome(report, :debt)
      end
    end

    test "a base config that does not parse is a note naming the syntax error", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", "[rules: [")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {report, stderr} = with_io(:stderr, fn -> run!(repo, mode: :check, base: "main") end)

      assert stderr == ""
      assert [note] = report.notes
      assert note =~ "could not read the base branch's .debt_ceiling.exs: "
      assert note =~ ".debt_ceiling.exs (base)"
      assert note =~ "; rule changes cannot be listed"
    end

    test "the base side's default paths come from the base commit's apps", %{repo: repo} do
      config(repo, inherits: [], own: [paths: ["src"]])
      GitRepo.write(repo, "apps/a/lib/a.ex", "a\n")
      GitRepo.write(repo, "apps/docs/README", "no lib here\n")
      GitRepo.commit(repo, "main with one app")
      GitRepo.branch(repo, "feature")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == []

      GitRepo.write(repo, "apps/b/lib/b.ex", "b\n")
      GitRepo.commit(repo, "add an app")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits]
    end

    test "a project in a subdirectory of its repository reads its own base side", %{repo: repo} do
      project = Path.join(repo, "sub")
      # The repository's top level has its own project, which must not be read.
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 9})
      GitRepo.write(repo, "apps/top/lib/t.ex", "t\n")
      config(project, inherits: [], debt: [paths: ["lib"]])
      baseline(project, :debt, %{"lib/a.ex" => 1})
      GitRepo.write(project, "lib/a.ex", "a\n")
      GitRepo.write(project, "apps/a/lib/a.ex", "a\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")

      unchanged = run!(project, mode: :check, base: "main")
      assert unchanged.lifecycle.changed_rules == []
      assert unchanged.notes == []

      stub(project, %{debt: %{"lib/a.ex" => 2}})
      baseline(project, :debt, %{"lib/a.ex" => 2})
      GitRepo.write(project, "apps/b/lib/b.ex", "b\n")
      GitRepo.commit(repo, "raise and add an app")

      report = run!(project, mode: :check, base: "main")

      assert %Outcome{status: :fail, base_total: 1, total: 2} = outcome(report, :debt)
      assert report.lifecycle.changed_rules == [:inherits]
    end

    test "evaluating the base config prints nothing", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", """
      IO.puts("hello from the base config")
      IO.warn("a warning from the base config")
      _ = fn unused -> :ok end
      [rules: [debt: [source: DebtCeiling.Test.StubSource]]]
      """)

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {{report, stdout}, stderr} =
        with_io(:stderr, fn -> with_io(fn -> run!(repo, mode: :check, base: "main") end) end)

      assert stdout == ""
      assert stderr == ""
      assert report.notes == []
      assert report.lifecycle.changed_rules == []
    end

    test "a failing base config's note carries the diagnostics it emitted", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", """
      IO.puts("hello from the base config")
      _ = fn unused -> :ok end
      raise "broken"
      """)

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {{report, stdout}, stderr} =
        with_io(:stderr, fn -> with_io(fn -> run!(repo, mode: :check, base: "main") end) end)

      assert stdout == ""
      assert stderr == ""
      assert [note] = report.notes
      assert note =~ "failed to load: broken"
      assert note =~ ~s(variable "unused" is unused)
      assert note =~ "; rule changes cannot be listed"
    end

    test "a base config with a syntax error or a non-keyword value makes every rule new",
         %{repo: repo} do
      for text <- ["[rules: [", ":not_a_list"] do
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "main-#{:erlang.phash2(text)}"])
        GitRepo.git(repo, ["rm", "-rfq", "--ignore-unmatch", "."])
        GitRepo.write(repo, ".debt_ceiling.exs", text)
        GitRepo.commit(repo, "base")
        base = "main-#{:erlang.phash2(text)}"
        GitRepo.branch(repo, "feature-#{:erlang.phash2(text)}")
        config(repo, debt: [])
        GitRepo.commit(repo, "feature")

        {report, stderr} = with_io(:stderr, fn -> run!(repo, mode: :check, base: base) end)
        assert stderr == ""
        assert [note] = report.notes
        assert note =~ "could not read the base branch's .debt_ceiling.exs: "
        assert report.lifecycle.new_rules == [:debt]
      end
    end

    test "base rules whose source module is gone are still listed as removed or changed",
         %{repo: repo} do
      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          rules: [
            debt: [source: StubSource],
            plugin: [source: Gone.Plugin.Source, policy: :ceiling],
            replaced: [source: Gone.Plugin.Source, policy: :ceiling],
            disabled: false
          ]
        )
      )

      baseline(repo, :debt, %{"lib/a.ex" => 1})
      baseline(repo, :replaced, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}, replaced: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [], replaced: [])
      GitRepo.commit(repo, "drop the plugin")

      report = run!(repo, mode: :check, base: "main")

      assert report.notes == []

      assert report.lifecycle == %{
               new_rules: [],
               removed_rules: [:plugin],
               changed_rules: [:replaced],
               missing_base_baselines: []
             }

      assert %Outcome{base_total: 1} = outcome(report, :debt)
      assert %Outcome{base_total: 1} = outcome(report, :replaced)
    end

    test "a base baseline that does not parse fails the rule at its tier", %{repo: repo} do
      for {broken, reason} <- [
            {"# rule: hard\n<<<<<<< HEAD\nlib/a.ex\t1\n=======\n>>>>>>> x\n",
             "it has merge conflict markers"},
            {"# rule: hard\n# version: 0\nlib/a.ex\t1\n", "unsupported version"},
            {"lib/a.ex\tzero\n", "count must be a positive integer"}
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
               missing_base_baselines: []
             }

      assert report.notes == []
    end
  end

  describe "options" do
    test ":rules limits which rules run and which baselines are written", %{repo: repo} do
      config(repo, a: [], b: [])
      stub(repo, %{a: %{"lib/a.ex" => 1}, b: %{"lib/b.ex" => 1}})

      report = run!(repo, mode: :update, rules: [:b])

      assert Enum.map(report.outcomes, & &1.rule) == [:b]
      assert report.written == [{:b, nil, 1}]
      refute File.exists?(Path.join(repo, ".debt_ceiling/a.txt"))
    end

    test "an empty rules list is an error", %{repo: repo} do
      config(repo, a: [])

      assert Runner.run(repo, rules: []) == {:error, "rules: [] selects no rules"}
    end

    test "an unknown rule name is an error", %{repo: repo} do
      config(repo, a: [])

      assert {:error, message} = Runner.run(repo, rules: [:a, :nope])
      assert message =~ ":nope"
      assert message =~ ":a"
    end

    test "today defaults to the current date and can be set", %{repo: repo} do
      config(repo, a: [])

      assert run!(repo, []).today == Date.utc_today()
      assert run!(repo, today: ~D[2026-01-02]).today == ~D[2026-01-02]
    end

    test "bad options are errors", %{repo: repo} do
      config(repo, a: [])

      assert {:error, message} = Runner.run(repo, mode: :fix)
      assert message =~ ":fix"
      assert {:error, _} = Runner.run(repo, rules: "a")
      assert {:error, _} = Runner.run(repo, base: :main)
      assert {:error, _} = Runner.run(repo, today: "2026-01-01")
      assert {:error, message} = Runner.run(repo, colour: true)
      assert message =~ ":colour"
    end

    test "the root is expanded, so a trailing slash or a relative path works", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})

      report = run!(repo, mode: :local, base: nil)
      assert report.root == repo

      relative = Path.relative_to(repo, File.cwd!(), force: true)
      assert run!(repo <> "/", []).root == repo
      assert run!(relative, []).root == repo
    end

    test "a write error names the baseline relative to the root", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.write(repo, ".debt_ceiling", "a file, not a directory\n")

      for root <- [repo, repo <> "/"] do
        assert %Outcome{status: :fail, error: "cannot create .debt_ceiling: " <> _} =
                 outcome(run!(root, mode: :update), :debt)
      end
    end

    test "a rule name that leaves .debt_ceiling/ is refused before anything is written", %{
      repo: repo
    } do
      project = Path.join(repo, "a/b")
      File.mkdir_p!(project)
      config(project, "../../escaped": [])
      stub(project, %{"../../escaped": %{"lib/a.ex" => 1}})

      assert {:error, message} = Runner.run(project, mode: :local)
      assert message =~ ~s(rule :"../../escaped")
      assert Path.wildcard(Path.join(repo, "**/escaped.txt"), match_dot: true) == []
    end

    test "config: runs an already-loaded config instead of loading the file", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{})
      {:ok, loaded} = DebtCeiling.Config.load(repo)
      GitRepo.write(repo, ".debt_ceiling.exs", "raise \"not read\"")

      assert %Outcome{status: :pass} = outcome(run!(repo, mode: :check, config: loaded), :debt)

      assert {:error, "config must be a DebtCeiling.Config, got: [rules: []]"} =
               Runner.run(repo, config: [rules: []])
    end

    test "config: whose root is another tree is an error", %{repo: repo} do
      config(repo, debt: [])
      {:ok, loaded} = DebtCeiling.Config.load(repo)
      other = GitRepo.new()
      on_exit(fn -> GitRepo.cleanup(other) end)

      assert {:error, message} = Runner.run(other, config: loaded)

      assert message ==
               "config root #{Path.expand(repo)} does not match run root #{Path.expand(other)}"

      assert {:ok, %Report{}} =
               Runner.run(Path.join(repo, "../#{Path.basename(repo)}"), config: loaded)
    end

    test "deadlines: that fail the run need a rule on debt tags", %{repo: repo} do
      note =
        "deadlines: [on_due: :fail] checks nothing: no rule has source: :debt_tags, which counts the " <>
          "calls of tagged code"

      for {deadlines, notes} <- [{"deadlines: [on_due: :fail], ", [note]}, {"", []}] do
        GitRepo.write(
          repo,
          ".debt_ceiling.exs",
          "[" <> deadlines <> "rules: [todos: [source: :regex, regex: ~r/TODO/, paths: []]]]"
        )

        assert run!(repo, []).notes == notes
      end
    end

    test "no config is the install message", %{repo: repo} do
      assert Runner.run(repo, []) ==
               {:error,
                "No .debt_ceiling.exs found. Run `mix igniter.install debt_ceiling`, or create one (see the README)."}
    end

    test "a broken config is its error", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", "[rules: [a: [tier: :hard]]]")

      assert {:error, message} = Runner.run(repo, [])
      assert message =~ "rule :a"
    end
  end

  describe "Report.exit_status/1" do
    defp report(mode, outcomes), do: %Report{root: "/r", mode: mode, outcomes: outcomes}

    defp ceiling(status, total, baseline_total) do
      %Outcome{
        rule: :r,
        policy: :ceiling,
        tier: :hard,
        status: status,
        total: total,
        baseline_total: baseline_total
      }
    end

    test "is 1 for any :fail and 0 otherwise" do
      assert Report.exit_status(report(:local, [])) == 0
      assert Report.exit_status(report(:local, [ceiling(:review, 1, 1)])) == 0
      assert Report.exit_status(report(:local, [ceiling(:pass, 1, 1), ceiling(:fail, 2, 1)])) == 1
    end

    test "reads only the statuses: the runner decides an uncommitted fall is a :fail" do
      assert Report.exit_status(report(:check, [ceiling(:pass, 1, 2)])) == 0
      assert Report.exit_status(report(:check, [ceiling(:fail, 1, 2)])) == 1
    end
  end
end
