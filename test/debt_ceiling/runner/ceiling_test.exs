defmodule DebtCeiling.Runner.CeilingTest do
  # Grouped ceiling rules (`group_by:`) through the runner; ungrouped rules are covered by
  # `DebtCeiling.RunnerTest`.
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Outcome, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  @path ".debt_ceiling/debt.txt"

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    %{repo: repo}
  end

  # `group_by: nil` configures the rule ungrouped.
  defp config(repo, spec) do
    spec = Keyword.merge([source: StubSource, group_by: 1], spec)
    spec = if spec[:group_by] == nil, do: Keyword.delete(spec, :group_by), else: spec
    GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: [debt: spec]], limit: :infinity))
  end

  # `%{{file, group} => n}`: findings keyed `[file, group]`; a key given as a list is used as is.
  defp stub(repo, counts) do
    entries =
      counts
      |> Enum.sort()
      |> Enum.flat_map(fn {key, n} ->
        key = key(key)
        List.duplicate([file: hd(key), key: key], n)
      end)

    GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: entries}, limit: :infinity))
  end

  defp baseline(repo, counts) do
    rows = Map.new(counts, fn {key, n} -> {key(key), n} end)
    GitRepo.write(repo, @path, Baseline.format(%Baseline{rule: :debt, rows: rows}))
  end

  defp key({file, group}), do: [file, group]
  defp key(key) when is_list(key), do: key

  defp rows(repo) do
    {:ok, b} = Baseline.read(repo, :debt)
    b.rows
  end

  defp text(repo), do: File.read!(Path.join(repo, @path))

  defp run!(repo, opts) do
    assert {:ok, %Report{outcomes: [%Outcome{rule: :debt} = outcome]} = report} =
             Runner.run(repo, opts)

    {report, outcome}
  end

  defp no_group_baseline(group),
    do: "no committed baseline for #{group}: run mix debt_ceiling and commit #{@path}"

  defp fall(group, changed, command \\ "mix debt_ceiling"),
    do: "uncommitted fall in #{group}: run #{command} and commit #{@path} (fell: #{changed})"

  # main: committed and counted A = 2, B = 1; then the branch `feature`.
  defp on_feature(repo, counts \\ %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1}) do
    config(repo, [])
    baseline(repo, counts)
    stub(repo, counts)
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
  end

  describe "local mode" do
    test "a call moved from one group to another fails and writes nothing", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1})
      before = text(repo)
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      {report, out} = run!(repo, mode: :local)

      assert %Outcome{status: :fail, violation: true, total: 3, baseline_total: 3} = out
      assert out.rose == [{["lib/a.ex", "B"], 1, 2}]
      assert report.written == []
      assert text(repo) == before
      assert Report.exit_status(report) == 1
    end

    test "a move within a group passes and rewrites the rows", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/b.ex", "A"} => 1})

      {report, out} = run!(repo, mode: :local)

      assert %Outcome{status: :pass, violation: false} = out
      assert report.written == [{:debt, 2, 2}]
      assert rows(repo) == %{["lib/a.ex", "A"] => 1, ["lib/b.ex", "A"] => 1}
    end

    test "a new group is seeded beside the others", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 1})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      {report, out} = run!(repo, mode: :local)

      assert %Outcome{status: :pass} = out
      assert [%{group: "A", status: :pass}, %{group: "B", status: :new}] = out.groups
      assert report.written == [{:debt, 1, 3}]
      assert rows(repo) == %{["lib/a.ex", "A"] => 1, ["lib/a.ex", "B"] => 2}
    end

    test "a missing baseline is seeded", %{repo: repo} do
      config(repo, [])
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      {report, _out} = run!(repo, mode: :local)

      assert report.written == [{:debt, nil, 3}]
      assert rows(repo) == %{["lib/a.ex", "A"] => 1, ["lib/a.ex", "B"] => 2}
    end

    test "a group that fell is lowered while another is seeded", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 3})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "C"} => 1})

      {report, _out} = run!(repo, mode: :local)

      assert report.written == [{:debt, 3, 2}]
      assert rows(repo) == %{["lib/a.ex", "A"] => 1, ["lib/a.ex", "C"] => 1}
    end

    test "with --base, a group above the base writes nothing, even one the file lacks", %{
      repo: repo
    } do
      on_feature(repo)
      # The branch drops B from the committed file and adds a call to it.
      baseline(repo, %{{"lib/a.ex", "A"} => 2})
      before = text(repo)
      stub(repo, %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 2})

      {report, out} = run!(repo, mode: :local, base: "main")

      assert %Outcome{status: :fail, violation: true} = out
      assert out.notes == ["B rose from 1 to 2 against the base branch"]
      assert report.written == []
      assert text(repo) == before
    end

    test "a finding key too short for group_by fails the rule, naming it and the key", %{
      repo: repo
    } do
      config(repo, group_by: 2)
      baseline(repo, %{{"lib/a.ex", "A"} => 1})
      before = text(repo)
      stub(repo, %{{"lib/a.ex", "A"} => 1})

      for mode <- [:local, :check] do
        {report, out} = run!(repo, mode: mode)

        assert %Outcome{status: :fail, error: error} = out

        assert error ==
                 ~s(rule debt: group_by: 2 needs finding keys with at least 3 columns, got: ["lib/a.ex", "A"])

        assert report.written == []
        assert text(repo) == before
      end
    end
  end

  describe "check mode" do
    test "a new group fails until its baseline is committed, whatever the tier", %{repo: repo} do
      for tier <- [:hard, :reviewed, :advisory] do
        config(repo, tier: tier)
        baseline(repo, %{{"lib/a.ex", "A"} => 1})
        stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

        {report, out} = run!(repo, mode: :check)

        assert %Outcome{status: :fail, violation: false} = out
        assert out.notes == [no_group_baseline("B")]
        assert report.written == []
        assert Report.exit_status(report) == 1
      end

      baseline(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})
      assert {_report, %Outcome{status: :pass, notes: []}} = run!(repo, mode: :check)
    end

    test "a group deleted from the committed file fails", %{repo: repo} do
      config(repo, [])
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1})
      baseline(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1})
      assert {_report, %Outcome{status: :pass}} = run!(repo, mode: :check)

      baseline(repo, %{{"lib/a.ex", "A"} => 1})

      assert {_report, %Outcome{status: :fail, notes: notes}} = run!(repo, mode: :check)
      assert notes == [no_group_baseline("B")]
    end

    test "an uncommitted fall is per group, even when the rule's total is unchanged", %{
      repo: repo
    } do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1, {"lib/a.ex", "C"} => 1})

      {_report, out} = run!(repo, mode: :check)

      assert %Outcome{status: :fail, violation: false, total: 3, baseline_total: 3} = out
      assert out.notes == [fall("A", "lib/a.ex A: 2 -> 1"), no_group_baseline("C")]
      assert out.reasons == [:uncommitted_fall, :no_baseline]
    end

    test "an uncommitted fall to zero names the group", %{repo: repo} do
      config(repo, tier: :advisory)
      baseline(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1})
      stub(repo, %{{"lib/a.ex", "A"} => 1})

      assert {_report, %Outcome{status: :fail, notes: notes}} = run!(repo, mode: :check)

      assert notes == [
               "gone B (baseline 1): nothing is counted in it any more",
               fall("B", "lib/a.ex B: 1 -> 0")
             ]
    end

    test "stale rows with equal group totals fail, and a local run writes them", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/b.ex", "A"} => 1})

      assert {_report, %Outcome{status: :fail, violation: false, notes: [note], reasons: reasons}} =
               run!(repo, mode: :check)

      assert reasons == [:stale_baseline]
      assert note =~ "(changed: lib/a.ex A: 2 -> 1, lib/b.ex A: 0 -> 1)"

      assert {%Report{written: [{:debt, 2, 2}]}, _} = run!(repo, mode: :local)
      assert {_report, %Outcome{status: :pass, notes: []}} = run!(repo, mode: :check)
    end

    test "a reviewed rule's rise in a group fails under --check, naming the group", %{repo: repo} do
      config(repo, tier: :reviewed)
      baseline(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      assert {_report, %Outcome{status: :fail, reasons: reasons, notes: notes}} =
               run!(repo, mode: :check)

      assert reasons == [:rise, :uncommitted_rise]

      assert ("uncommitted rise in B: run mix debt_ceiling.update and commit #{@path} " <>
                "(rose: lib/a.ex B: 1 -> 2)") in notes
    end

    test "a rise in one group fails", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      assert {_report, %Outcome{status: :fail, violation: true, notes: notes}} =
               run!(repo, mode: :check)

      assert notes == [
               "B rose from 1 to 2 against the committed baseline",
               # A plain run writes nothing for a rule that rose, so the advice is the update.
               fall("A", "lib/a.ex A: 2 -> 1", "mix debt_ceiling.update")
             ]
    end

    test "a note about a fall lists the rows that fell, not the ones that rose", %{repo: repo} do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 3})
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/b.ex", "A"} => 1})

      assert {_report, %Outcome{status: :fail, notes: [note]}} = run!(repo, mode: :check)
      assert note == fall("A", "lib/a.ex A: 3 -> 1")
    end

    test "rows too short for the group column are named once, apart from the groups", %{
      repo: repo
    } do
      config(repo, [])
      baseline(repo, %{{"lib/a.ex", "A"} => 2, ["lib/old.ex"] => 4})
      stub(repo, %{{"lib/a.ex", "A"} => 1})

      assert {_report, %Outcome{status: :fail, notes: notes}} = run!(repo, mode: :check)

      assert notes == [
               "uncommitted fall: run mix debt_ceiling and commit #{@path} (fell: lib/old.ex: 4 -> 0)",
               fall("A", "lib/a.ex A: 2 -> 1")
             ]
    end

    test "committed rows too short for the group column are an uncommitted fall", %{repo: repo} do
      config(repo, [])
      stub(repo, %{{"lib/a.ex", "A"} => 1})
      baseline(repo, %{{"lib/a.ex", "A"} => 1, ["lib/old.ex"] => 4})

      {_report, out} = run!(repo, mode: :check)

      assert %Outcome{status: :fail, violation: false} = out

      assert out.notes == [
               "uncommitted fall: run mix debt_ceiling and commit #{@path} (fell: lib/old.ex: 4 -> 0)"
             ]

      # A local run rewrites the file without them, and --check then passes.
      assert {%Report{written: [{:debt, 5, 1}]}, _} = run!(repo, mode: :local)
      assert {_report, %Outcome{status: :pass, notes: []}} = run!(repo, mode: :check)
    end

    test "no committed baseline is the rule's note, not one per group", %{repo: repo} do
      config(repo, [])
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 1})

      assert {_report, %Outcome{status: :fail, notes: notes}} = run!(repo, mode: :check)
      assert notes == ["no committed baseline: run mix debt_ceiling and commit #{@path}"]
    end
  end

  describe "the base side" do
    test "a group the base does not have is new and passes", %{repo: repo} do
      on_feature(repo)
      counts = %{{"lib/a.ex", "A"} => 2, {"lib/a.ex", "B"} => 1, {"lib/c.ex", "C"} => 4}
      stub(repo, counts)
      baseline(repo, counts)
      GitRepo.commit(repo, "tag C")

      {report, out} = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :pass, violation: false, base_total: 3} = out
      assert out.notes == ["new C: 4"]

      assert Enum.find(out.groups, &(&1.group == "C")) ==
               %{
                 group: "C",
                 total: 4,
                 baseline_total: 4,
                 base_total: nil,
                 base: :missing,
                 status: :new
               }

      assert Report.exit_status(report) == 0
    end

    test "a move between groups fails against the base though the committed file matches", %{
      repo: repo
    } do
      on_feature(repo)
      counts = %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2}
      stub(repo, counts)
      baseline(repo, counts)
      GitRepo.commit(repo, "move a call")

      {report, out} = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, violation: true, total: 3, base_total: 3} = out
      assert out.rose == [{["lib/a.ex", "B"], 1, 2}]
      assert out.notes == ["B rose from 1 to 2 against the base branch"]
      assert Report.exit_status(report) == 1
    end

    test "a group that fell to zero on the branch is a fall", %{repo: repo} do
      on_feature(repo)
      stub(repo, %{{"lib/a.ex", "A"} => 2})
      baseline(repo, %{{"lib/a.ex", "A"} => 2})
      GitRepo.commit(repo, "drop B")

      {_report, out} = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :pass, notes: ["gone B (base 1): nothing" <> _]} = out

      assert Enum.find(out.groups, &(&1.group == "B")) ==
               %{
                 group: "B",
                 total: 0,
                 baseline_total: nil,
                 base_total: 1,
                 base: :known,
                 status: :gone
               }
    end

    test "a tag with no call sites on the base gains one and is refused (Review Focus 5)", %{
      repo: repo
    } do
      tag = ["lib/p.ex", "(tag)", "P.f/1"]
      call = ["lib/o.ex", "O.g/0", "P.f/1"]
      config(repo, group_by: 2)
      baseline(repo, %{tag => 1})
      stub(repo, %{tag => 1})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, group_by: 2)
      stub(repo, %{tag => 1, call => 1})
      baseline(repo, %{tag => 1, call => 1})
      GitRepo.commit(repo, "call the tagged function")

      {report, out} = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, violation: true} = out
      assert out.rose == [{call, 0, 1}]
      assert out.notes == ["P.f/1 rose from 1 to 2 against the base branch"]
      assert Report.exit_status(report) == 1
    end

    test "a base baseline without the group column is compared on the rule's total", %{
      repo: repo
    } do
      # main had the rule ungrouped, with one-column rows; the branch groups it and adds calls.
      config(repo, group_by: nil)
      baseline(repo, %{["lib/a.ex"] => 1})
      stub(repo, %{["lib/a.ex"] => 1})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, [])
      stub(repo, %{{"lib/a.ex", "A"} => 5})
      baseline(repo, %{{"lib/a.ex", "A"} => 5})
      GitRepo.commit(repo, "group the rule")

      {report, out} = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, violation: true, base_total: 1} = out
      assert out.notes == ["rose from 1 to 5 against the base branch"]
      assert [%{group: "A", base_total: nil, status: :pass}] = out.groups
      assert report.lifecycle.changed_rules == [:debt]
      assert Report.exit_status(report) == 1
    end

    test "update writes the rise, and the base side still refuses it", %{repo: repo} do
      on_feature(repo)
      stub(repo, %{{"lib/a.ex", "A"} => 1, {"lib/a.ex", "B"} => 2})

      {report, out} = run!(repo, mode: :update, base: "main")

      assert report.written == [{:debt, 3, 3}]
      assert rows(repo) == %{["lib/a.ex", "A"] => 1, ["lib/a.ex", "B"] => 2}
      assert %Outcome{status: :fail, violation: true} = out
      assert out.notes == ["B rose from 1 to 2 against the base branch"]
    end
  end
end
