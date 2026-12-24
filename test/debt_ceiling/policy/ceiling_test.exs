defmodule DebtCeiling.Policy.CeilingTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Finding, Outcome, Rule}
  alias DebtCeiling.Policy.Ceiling

  defp rule(tier \\ :hard),
    do: Rule.new(name: :r, source: __MODULE__, policy: :ceiling, tier: tier)

  defp finding(file), do: Finding.new(rule: :r, kind: :k, file: file, message: "m")

  defp findings(counts),
    do: Enum.flat_map(counts, fn {file, n} -> List.duplicate(finding(file), n) end)

  defp baseline(counts),
    do: %Baseline{rule: :r, rows: Map.new(counts, fn {file, n} -> {[file], n} end)}

  test "equal totals pass" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), baseline(%{"a" => 2}), nil)

    assert %Outcome{
             status: :pass,
             total: 2,
             baseline_total: 2,
             base_total: nil,
             rose: [],
             notes: []
           } =
             out

    assert out.rule == :r and out.policy == :ceiling and out.tier == :hard
    assert out.error == nil and out.new == [] and out.resolved == []
  end

  test "findings given are carried on the outcome" do
    fs = findings(%{"a" => 2})
    assert Ceiling.evaluate(rule(), fs, baseline(%{"a" => 2}), nil).findings == fs
  end

  test "a rise fails for hard, reviews for reviewed, passes with a note for advisory" do
    fs = findings(%{"a" => 3})
    committed = baseline(%{"a" => 2})

    hard = Ceiling.evaluate(rule(:hard), fs, committed, nil)
    assert hard.status == :fail
    assert hard.rose == [{["a"], 2, 3}]
    assert Ceiling.evaluate(rule(:reviewed), fs, committed, nil).status == :review

    advisory = Ceiling.evaluate(rule(:advisory), fs, committed, nil)
    assert advisory.status == :pass
    assert advisory.notes == ["rose from 2 to 3 against the committed baseline"]
  end

  test "a move between keys with an equal total passes" do
    out = Ceiling.evaluate(rule(), findings(%{"b" => 2}), baseline(%{"a" => 2}), nil)
    assert out.status == :pass
    assert out.rose == [{["b"], 0, 2}]
  end

  test "rose names only the keys that grew, sorted" do
    fs = findings(%{"a" => 1, "b" => 3, "c" => 2, "d" => 1})
    committed = baseline(%{"a" => 2, "b" => 1, "c" => 2})
    out = Ceiling.evaluate(rule(), fs, committed, nil)
    assert out.status == :fail
    assert out.rose == [{["b"], 1, 3}, {["d"], 0, 1}]
  end

  test "a fall passes" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 1}), baseline(%{"a" => 3}), nil)
    assert out.status == :pass
    assert out.rose == []
    assert out.total == 1 and out.baseline_total == 3
  end

  test "a base rise fails even when the committed file was raised to match" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 5}), baseline(%{"a" => 5}), 3)
    assert out.status == :fail
    assert out.base_total == 3
    assert out.notes == ["rose from 3 to 5 against the base branch"]
    assert out.reasons == [:rise]
  end

  test "a count equal to the base total passes" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 3}), baseline(%{"a" => 3}), 3)
    assert out.status == :pass
    assert out.reasons == []
    assert out.notes == []
  end

  test "a base rise reviews for reviewed and passes for advisory" do
    fs = findings(%{"a" => 5})
    committed = baseline(%{"a" => 5})
    assert Ceiling.evaluate(rule(:reviewed), fs, committed, 3).status == :review
    out = Ceiling.evaluate(rule(:advisory), fs, committed, 3)
    assert out.status == :pass
    assert out.notes == ["rose from 3 to 5 against the base branch"]
  end

  test "a missing base gives the new rule note and no violation" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), baseline(%{"a" => 2}), :missing)
    assert out.status == :pass
    assert out.base_total == nil
    assert out.notes == ["new rule: 2"]
  end

  test "a base baseline names the keys that rose against it, before the committed rows" do
    committed = baseline(%{"a" => 2, "b" => 1})
    base = baseline(%{"a" => 2})
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2, "b" => 1}), committed, base)

    assert %Outcome{status: :fail, violation: true, base_total: 2, baseline_total: 3} = out
    assert out.rose == [{["b"], 0, 1}]
    assert out.notes == ["rose from 2 to 3 against the base branch"]
  end

  test "without a rise against the base, rose compares with the committed rows" do
    committed = baseline(%{"a" => 1})
    base = baseline(%{"a" => 5})
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), committed, base)

    assert out.rose == [{["a"], 1, 2}]
    assert out.base_total == 5
  end

  test "a base config without a base baseline gives its own note and no violation" do
    out =
      Ceiling.evaluate(rule(), findings(%{"a" => 2}), baseline(%{"a" => 2}), :missing_baseline)

    assert %Outcome{status: :pass, violation: false, base_total: nil} = out
    assert out.notes == ["the base branch configures this rule but has no baseline for it: 2"]
  end

  test "a missing committed baseline is no violation and notes it" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), :missing, nil)
    assert out.status == :pass
    assert out.baseline_total == nil
    assert out.rose == []
    assert out.notes == ["no baseline yet"]
  end

  test "a missing committed baseline still fails against a base total" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), :missing, 1)
    assert out.status == :fail
    assert out.notes == ["no baseline yet", "rose from 1 to 2 against the base branch"]
  end

  test "a missing committed baseline with a missing base is no violation" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 2}), :missing, :missing)
    assert out.status == :pass
    assert out.baseline_total == nil and out.base_total == nil
    assert out.notes == ["no baseline yet", "new rule: 2"]
  end

  test "no findings and an empty baseline pass" do
    out = Ceiling.evaluate(rule(), [], baseline(%{}), nil)
    assert out.status == :pass and out.total == 0 and out.baseline_total == 0
  end

  test "multi-column keys are counted by the whole key" do
    f = Finding.new(rule: :r, kind: :k, file: "a", key: ["a", "x"], message: "m")
    committed = %Baseline{rule: :r, rows: %{["a", "x"] => 1}}
    assert Ceiling.evaluate(rule(), [f, f], committed, nil).rose == [{["a", "x"], 1, 2}]
  end

  test "violation is true for a rise even when the tier makes it a pass" do
    rising = findings(%{"a" => 3})
    assert Ceiling.evaluate(rule(:advisory), rising, baseline(%{"a" => 2}), nil).violation
    assert Ceiling.evaluate(rule(:hard), rising, baseline(%{"a" => 2}), nil).violation

    assert Ceiling.evaluate(rule(:hard), findings(%{"a" => 2}), baseline(%{"a" => 2}), 1).violation

    refute Ceiling.evaluate(rule(), findings(%{"a" => 2}), baseline(%{"a" => 2}), 2).violation
  end

  describe "allow_rise" do
    defp allowing(opts \\ [], to \\ 24, tier \\ :hard) do
      Rule.new(
        name: :r,
        source: __MODULE__,
        policy: :ceiling,
        tier: tier,
        opts: [allow_rise: [to: to, reason: "tenant migration"]] ++ opts
      )
    end

    defp total(n), do: findings(%{"a" => n})
    defp committed(n), do: baseline(%{"a" => n})

    test "a rise against the base branch within `to` is a review, with a note" do
      out = Ceiling.evaluate(allowing(), total(22), committed(22), committed(20))

      assert %Outcome{status: :review, violation: true, total: 22, base_total: 20} = out
      assert out.reasons == [:rise]
      assert out.allow_rise == %{to: 24, reason: "tenant migration", applied: true, left: 4}

      assert out.notes == [
               "rose from 20 to 22 against the base branch",
               "allow_rise: the total rose from 20 to 22 against the base branch, which is " <>
                 "allowed up to 24, leaving 2: tenant migration"
             ]

      # Up to and including `to`, whatever the base's total was.
      assert Ceiling.evaluate(allowing(), total(24), committed(24), committed(1)).status ==
               :review
    end

    test "above `to` it fails, and the note says by how much" do
      out = Ceiling.evaluate(allowing(), total(27), committed(27), committed(20))

      assert %Outcome{status: :fail, violation: true} = out
      assert out.allow_rise == %{to: 24, reason: "tenant migration", applied: false, left: 4}

      assert out.notes == [
               "rose from 20 to 27 against the base branch",
               "allow_rise: the total is 3 above the 24 that allow_rise allows " <>
                 "(base 20, now 27): tenant migration"
             ]
    end

    test "it never excuses a rise over the committed baseline" do
      # The person did not run update: the file lags the count, as well as the base.
      out = Ceiling.evaluate(allowing(), total(22), committed(20), committed(20))
      assert %Outcome{status: :fail, violation: true} = out
      assert out.allow_rise.applied == false
      refute Enum.any?(out.notes, &(&1 =~ "which is allowed"))

      # And with no base to compare with.
      assert Ceiling.evaluate(allowing(), total(22), committed(20), nil).status == :fail
    end

    test "it does not touch a total that did not rise" do
      out = Ceiling.evaluate(allowing(), total(20), committed(20), committed(20))
      assert %Outcome{status: :pass, violation: false} = out
      assert out.allow_rise == %{to: 24, reason: "tenant migration", applied: false, left: 4}

      # Nothing rose, and the run still says what is open to every pull request.
      assert out.notes == [
               "allow_rise: room for 4 more (base 20, up to 24), open to every pull request until " <>
                 "the line is deleted: tenant migration"
             ]

      # No base, no such note: it is for a run with `--base`.
      assert Ceiling.evaluate(allowing(), total(20), committed(20), nil).notes == []
    end

    test "a base total at `to` or more says the allowance allows nothing and can be deleted" do
      stale =
        "allow_rise: the base branch's total is already 24, so allow_rise to: 24 allows nothing " <>
          "any more and can be deleted"

      out = Ceiling.evaluate(allowing(), total(24), committed(24), committed(24))
      assert %Outcome{status: :pass, notes: [^stale]} = out

      # A rise from there is above `to`.
      out = Ceiling.evaluate(allowing(), total(25), committed(25), committed(24))
      assert out.status == :fail
      assert List.last(out.notes) == stale
      assert Enum.any?(out.notes, &(&1 =~ "1 above the 24"))

      # Below `to` it says what is left instead.
      assert [note] = Ceiling.evaluate(allowing(), total(23), committed(23), committed(23)).notes
      assert note =~ "room for 1 more (base 23, up to 24)"
    end

    test "an allowance the base has used up excuses nothing, even when a move lowers the total" do
      rule = allowing(group_by: 1)
      base = rows(%{{"a", "A"} => 20, {"a", "B"} => 10})
      counts = %{{"a", "A"} => 5, {"a", "B"} => 11}

      out = Ceiling.evaluate(rule, calls(counts), rows(counts), base)
      assert %Outcome{status: :fail, violation: true, total: 16} = out
      assert out.allow_rise.applied == false
      assert [note] = Enum.filter(out.notes, &(&1 =~ "allow_rise"))
      assert note =~ "allows nothing any more and can be deleted"
    end

    test "a rule without allow_rise, or not hard, is judged as it was" do
      assert Ceiling.evaluate(rule(), total(22), committed(22), committed(20)).allow_rise == nil
      assert Ceiling.evaluate(rule(), total(22), committed(22), committed(20)).status == :fail

      out = Ceiling.evaluate(allowing([], 24, :reviewed), total(22), committed(22), committed(20))
      assert %Outcome{status: :review, allow_rise: nil} = out
      assert length(out.notes) == 1
    end

    test "a group's rise against the base is allowed by the rule's total" do
      rule = allowing(group_by: 1)
      base = rows(%{{"a", "A"} => 1, {"a", "B"} => 1})
      counts = %{{"a", "A"} => 1, {"a", "B"} => 2}

      out = Ceiling.evaluate(rule, calls(counts), rows(counts), base)
      assert %Outcome{status: :review, violation: true, total: 3} = out
      assert out.allow_rise.applied

      assert List.last(out.notes) =~
               "allow_rise: the total rose from 2 to 3 against the base branch, which is allowed up to 24"

      # A call moved between groups does not change the total: nothing rose that the allowance is for.
      moved = %{{"a", "A"} => 0, {"a", "B"} => 2}
      out = Ceiling.evaluate(rule, calls(moved), rows(moved), base)
      assert %Outcome{status: :fail, total: 2, violation: true} = out
      assert out.allow_rise.applied == false
      assert Enum.any?(out.notes, &(&1 =~ "the total did not rise (base 2, now 2)"))
      assert Enum.any?(out.notes, &(&1 =~ "rose: B by 1"))
      refute Enum.any?(out.notes, &(&1 =~ "the total rose from 2 to 2"))

      # Over `to`, or over the committed baseline, it fails.
      small = allowing([group_by: 1], 2)
      assert Ceiling.evaluate(small, calls(counts), rows(counts), base).status == :fail
      assert Ceiling.evaluate(rule, calls(counts), rows(base_counts(base)), base).status == :fail
    end

    defp base_counts(%Baseline{rows: rows}), do: Map.new(rows, fn {[f, g], n} -> {{f, g}, n} end)

    test "the groups' rises together may use only what the total has left" do
      # Headroom 2 (base 20, to 22): one group rises by 2 and another falls by 1, so the total rises by 1.
      rule = allowing([group_by: 1], 22)
      base = rows(%{{"a", "A"} => 10, {"a", "B"} => 10})
      counts = %{{"a", "A"} => 9, {"a", "B"} => 12}
      out = Ceiling.evaluate(rule, calls(counts), rows(counts), base)

      assert %Outcome{status: :review, total: 21} = out
      assert out.allow_rise.applied

      counts = %{{"a", "A"} => 5, {"a", "B"} => 12, {"a", "C"} => 5}
      out = Ceiling.evaluate(rule, calls(counts), rows(counts), base)

      assert %Outcome{status: :fail, total: 22, violation: true} = out
      assert out.allow_rise.applied == false

      assert Enum.any?(
               out.notes,
               &(&1 =~ "the groups rose by 7 together over their base totals (B by 2, C by 5)" and
                   &1 =~ "may rise by 2 at most (base 20, allowed up to 22)")
             )
    end

    test "a group the base lacks rises from 0" do
      rule = allowing([group_by: 1], 22)
      base = rows(%{{"a", "A"} => 10, {"a", "B"} => 10})

      # A is paid back by 3, B rose by 1 and a new group has 4: the total rose by 2, the groups by 5.
      counts = %{{"a", "A"} => 7, {"a", "B"} => 11, {"a", "C"} => 4}
      out = Ceiling.evaluate(rule, calls(counts), rows(counts), base)
      assert %Outcome{status: :fail, total: 22} = out

      assert Enum.any?(
               out.notes,
               &(&1 =~ "rose by 5 together over their base totals (B by 1, C by 4)")
             )
    end

    test "a group the committed file has with a higher count is not excused" do
      rule = allowing(group_by: 1)
      base = rows(%{{"a", "A"} => 1, {"a", "B"} => 1})
      counts = %{{"a", "A"} => 1, {"a", "B"} => 2}
      committed = rows(%{{"a", "A"} => 1, {"a", "B"} => 1})

      out = Ceiling.evaluate(rule, calls(counts), committed, base)
      assert %Outcome{status: :fail} = out
      assert out.allow_rise.applied == false
    end
  end

  describe "group_by" do
    defp grouped(tier \\ :hard, column \\ 1),
      do:
        Rule.new(
          name: :r,
          source: __MODULE__,
          policy: :ceiling,
          tier: tier,
          opts: [group_by: column]
        )

    # `%{{file, group} => n}` as findings keyed `[file, group]`.
    defp calls(counts) do
      Enum.flat_map(counts, fn {{file, group}, n} ->
        List.duplicate(
          Finding.new(rule: :r, kind: :k, file: file, key: [file, group], message: "m"),
          n
        )
      end)
    end

    defp rows(counts),
      do: %Baseline{
        rule: :r,
        rows: Map.new(counts, fn {{file, group}, n} -> {[file, group], n} end)
      }

    # `base_total` as the base side says it: a number, `:missing` (it lacks the group) or nil (unknown).
    defp group(name, total, baseline_total, base_total, status) do
      {base_total, base} =
        case base_total do
          :missing -> {nil, :missing}
          nil -> {nil, :unknown}
          total -> {total, :known}
        end

      %{
        group: name,
        total: total,
        baseline_total: baseline_total,
        base_total: base_total,
        base: base,
        status: status
      }
    end

    # A debt tag's own finding: it has the count 0, so its row is a ceiling of 0.
    defp tag_finding(group),
      do:
        Finding.new(
          rule: :r,
          kind: :tag,
          file: "lib/a.ex",
          key: ["(tag)", group],
          count: 0,
          message: "m"
        )

    test "a group that has only a row of 0 has the ceiling 0: its first finding is a rise, not new" do
      zero = rows(%{{"(tag)", "A"} => 0})

      for {committed, base} <- [{zero, nil}, {zero, zero}, {:missing, zero}] do
        out =
          Ceiling.evaluate(
            grouped(),
            [tag_finding("A")] ++ calls(%{{"b", "A"} => 1}),
            committed,
            base
          )

        assert %Outcome{status: :fail, violation: true, total: 1} = out
        assert [%{group: "A", status: :rose, total: 1}] = out.groups
      end
    end

    test "a tag with no calls and a row of 0 passes, and one that is new is new" do
      zero = rows(%{{"(tag)", "A"} => 0})
      fs = [tag_finding("A")]

      assert %Outcome{status: :pass, total: 0, baseline_total: 0, groups: [g]} =
               Ceiling.evaluate(grouped(), fs, zero, zero)

      assert %{total: 0, baseline_total: 0, base_total: 0, status: :pass} = g

      new = Ceiling.evaluate(grouped(), fs, :missing, rows(%{}))
      assert [%{group: "A", total: 0, status: :new}] = new.groups
      assert new.notes == ["no baseline yet", "new A: 0"]
    end

    test "a group whose tag vanished is gone even when its total was 0" do
      zero = rows(%{{"(tag)", "A"} => 0})

      for {committed, base, side} <- [{zero, nil, "baseline"}, {zero, zero, "base"}] do
        out = Ceiling.evaluate(grouped(), [], committed, base)
        assert [%{group: "A", total: 0, status: :gone}] = out.groups
        assert [note] = out.notes
        assert note =~ "gone A (#{side} 0)"
        assert out.status == :pass
      end
    end

    test "a group's rise fails while the rule's total is unchanged (a call moved between groups)" do
      committed = rows(%{{"a", "A"} => 2, {"a", "B"} => 1})

      out =
        Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1, {"a", "B"} => 2}), committed, nil)

      assert %Outcome{status: :fail, violation: true, total: 3, baseline_total: 3} = out
      assert out.rose == [{["a", "B"], 1, 2}]
      assert out.notes == ["B rose from 1 to 2 against the committed baseline"]

      assert out.groups == [
               group("A", 1, 2, nil, :pass),
               group("B", 2, 1, nil, :rose)
             ]
    end

    test "the same move fails an ungrouped rule only when its total rises" do
      committed = %Baseline{rule: :r, rows: %{["a", "A"] => 2, ["a", "B"] => 1}}
      out = Ceiling.evaluate(rule(), calls(%{{"a", "A"} => 1, {"a", "B"} => 2}), committed, nil)
      assert %Outcome{status: :pass, violation: false, groups: []} = out
    end

    test "a move within a group passes and rose is empty" do
      committed = rows(%{{"a", "A"} => 2})

      out =
        Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1, {"b", "A"} => 1}), committed, nil)

      assert %Outcome{status: :pass, violation: false, rose: [], notes: []} = out
      assert out.groups == [group("A", 2, 2, nil, :pass)]
    end

    test "a rise is judged at the rule's tier" do
      committed = rows(%{{"a", "A"} => 1})
      fs = calls(%{{"a", "A"} => 2})

      assert %Outcome{status: :review, violation: true} =
               Ceiling.evaluate(grouped(:reviewed), fs, committed, nil)

      assert %Outcome{status: :pass, violation: true} =
               Ceiling.evaluate(grouped(:advisory), fs, committed, nil)
    end

    test "a group absent from the committed baseline is new, not a violation" do
      committed = rows(%{{"a", "A"} => 1})

      out =
        Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1, {"a", "B"} => 4}), committed, nil)

      assert %Outcome{status: :pass, violation: false, rose: [], notes: []} = out
      assert out.groups == [group("A", 1, 1, nil, :pass), group("B", 4, nil, nil, :new)]
    end

    test "without a committed baseline every group is new" do
      out = Ceiling.evaluate(grouped(), calls(%{{"a", "B"} => 1, {"a", "A"} => 2}), :missing, nil)

      assert %Outcome{status: :pass, baseline_total: nil, notes: ["no baseline yet"]} = out
      assert out.groups == [group("A", 2, nil, nil, :new), group("B", 1, nil, nil, :new)]
    end

    test "a group that fell to zero is listed with total 0" do
      committed = rows(%{{"a", "A"} => 1, {"a", "B"} => 2})
      out = Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1}), committed, nil)

      assert %Outcome{status: :pass, total: 1, baseline_total: 3} = out
      assert out.groups == [group("A", 1, 1, nil, :pass), group("B", 0, 2, nil, :gone)]
      assert out.notes == ["gone B (baseline 2): nothing is counted in it any more"]
    end

    test "a group gone against the base is compared with the base, and never fails by itself" do
      base = rows(%{{"a", "A"} => 1, {"a", "B"} => 3})
      # The committed file already lacks B, and still has C, which the base never had.
      committed = rows(%{{"a", "A"} => 1, {"a", "C"} => 1})
      out = Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1}), committed, base)

      assert %Outcome{status: :pass, violation: false, rose: []} = out
      assert out.notes == ["gone B (base 3): nothing is counted in it any more"]

      assert out.groups == [
               group("A", 1, 1, 1, :pass),
               group("B", 0, nil, 3, :gone),
               group("C", 0, 1, :missing, :pass)
             ]
    end

    test "a tag's group cannot fall to nothing, so a gone one has lost its tag" do
      rule = %{grouped() | source: DebtCeiling.Sources.DebtTags}
      out = Ceiling.evaluate(rule, [], rows(%{{"a", "S.f/2"} => 3}), nil)

      assert out.notes == [
               "gone S.f/2 (baseline 3): its tag was removed or renamed, or is not compiled in this " <>
                 "environment (or is a dependency's, no longer called)"
             ]
    end

    test "groups are sorted by name" do
      fs = calls(%{{"a", "zeta"} => 1, {"a", "Alpha"} => 1, {"a", "mid"} => 1})
      out = Ceiling.evaluate(grouped(), fs, :missing, nil)
      assert Enum.map(out.groups, & &1.group) == ["Alpha", "mid", "zeta"]
    end

    test "a group's rise against the base fails even when the committed file was raised to match" do
      base = rows(%{{"a", "A"} => 2, {"a", "B"} => 1})
      counts = %{{"a", "A"} => 1, {"a", "B"} => 2}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)

      assert %Outcome{status: :fail, violation: true, total: 3, base_total: 3} = out
      assert out.rose == [{["a", "B"], 1, 2}]
      assert out.notes == ["B rose from 1 to 2 against the base branch"]
      assert out.groups == [group("A", 1, 1, 2, :pass), group("B", 2, 2, 1, :rose)]
    end

    test "a group absent from the base baseline is new, with a note and no violation" do
      base = rows(%{{"a", "A"} => 1})
      counts = %{{"a", "A"} => 1, {"b", "C"} => 3}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)

      assert %Outcome{status: :pass, violation: false, rose: []} = out
      assert out.notes == ["new C: 3"]
      assert out.groups == [group("A", 1, 1, 1, :pass), group("C", 3, 3, :missing, :new)]
    end

    test "a group the base has and HEAD does not is a fall" do
      base = rows(%{{"a", "A"} => 1, {"a", "B"} => 2})
      counts = %{{"a", "A"} => 1}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)

      assert %Outcome{status: :pass, violation: false} = out
      assert out.notes == ["gone B (base 2): nothing is counted in it any more"]
      assert out.groups == [group("A", 1, 1, 1, :pass), group("B", 0, nil, 2, :gone)]
    end

    test "rose lists the rose groups' rows from the side each rose against" do
      # A rose against both sides, B against the base only, C against the committed baseline only.
      committed =
        rows(%{
          {"a", "A"} => 1,
          {"a", "B"} => 3,
          {"b", "B"} => 1,
          {"a", "C"} => 1,
          {"a", "D"} => 1
        })

      base = rows(%{{"a", "A"} => 1, {"a", "B"} => 1, {"a", "C"} => 5, {"a", "D"} => 1})

      fs =
        calls(%{
          {"a", "A"} => 2,
          {"a", "B"} => 3,
          {"b", "B"} => 1,
          {"a", "C"} => 2,
          {"a", "D"} => 1
        })

      out = Ceiling.evaluate(grouped(), fs, committed, base)

      assert out.rose == [
               {["a", "A"], 1, 2},
               {["a", "B"], 1, 3},
               {["a", "C"], 1, 2},
               {["b", "B"], 0, 1}
             ]

      assert out.notes == [
               "A rose from 1 to 2 against the committed baseline",
               "C rose from 1 to 2 against the committed baseline",
               "A rose from 1 to 2 against the base branch",
               "B rose from 1 to 4 against the base branch"
             ]

      assert Enum.map(out.groups, & &1.status) == [:rose, :rose, :rose, :pass]
    end

    test "a tag whose callee has no call sites on the base is refused a rise (Review Focus 5)" do
      tag = ["lib/p.ex", "(tag)", "P.f/1"]
      call = ["lib/o.ex", "O.g/0", "P.f/1"]
      base = %Baseline{rule: :r, rows: %{tag => 1}}
      committed = %Baseline{rule: :r, rows: %{tag => 1, call => 1}}

      fs =
        for key <- [tag, call],
            do: Finding.new(rule: :r, kind: :k, file: hd(key), key: key, message: "m")

      out = Ceiling.evaluate(grouped(:hard, 2), fs, committed, base)

      assert %Outcome{status: :fail, violation: true, base_total: 1} = out
      assert out.rose == [{call, 0, 1}]
      assert out.notes == ["P.f/1 rose from 1 to 2 against the base branch"]
      assert out.groups == [group("P.f/1", 2, 2, 1, :rose)]
    end

    test "a new rule's groups are all new; the note is the rule's" do
      counts = %{{"a", "A"} => 2}

      for base <- [:missing, :missing_baseline] do
        out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)
        assert %Outcome{status: :pass, violation: false, base_total: nil, notes: [note]} = out

        assert note in [
                 "new rule: 2",
                 "the base branch configures this rule but has no baseline for it: 2"
               ]

        assert out.groups == [group("A", 2, 2, :missing, :new)]
      end
    end

    test "a base known only by its total is judged on the rule's total" do
      counts = %{{"a", "A"} => 3}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), 2)

      assert %Outcome{status: :fail, violation: true, base_total: 2} = out
      assert out.notes == ["rose from 2 to 3 against the base branch"]
      assert out.groups == [group("A", 3, 3, nil, :pass)]
    end

    test "a base with rows too short for the group column is judged on the rule's total" do
      counts = %{{"a", "A"} => 5}
      base = %Baseline{rule: :r, rows: %{["a"] => 1}}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)

      assert %Outcome{status: :fail, violation: true, base_total: 1, rose: []} = out
      assert out.notes == ["rose from 1 to 5 against the base branch"]
      assert out.groups == [group("A", 5, 5, nil, :pass)]
    end

    test "a base with some short rows is judged on the rule's total, not per group" do
      # Per group, B would be new; on the rule's total, 3 rose to 4.
      counts = %{{"a", "A"} => 1, {"a", "B"} => 3}
      base = %Baseline{rule: :r, rows: %{["a"] => 2, ["a", "A"] => 1}}
      out = Ceiling.evaluate(grouped(), calls(counts), rows(counts), base)

      assert %Outcome{status: :fail, violation: true, base_total: 3} = out
      assert out.notes == ["rose from 3 to 4 against the base branch"]
      assert out.groups == [group("A", 1, 1, nil, :pass), group("B", 3, 3, nil, :pass)]

      equal =
        Ceiling.evaluate(grouped(), calls(%{{"a", "B"} => 3}), rows(%{{"a", "B"} => 3}), base)

      assert %Outcome{status: :pass, violation: false, notes: []} = equal
    end

    test "a baseline row without the group column belongs to no group" do
      committed = %Baseline{rule: :r, rows: %{["a"] => 5, ["a", "A"] => 1}}

      out =
        Ceiling.evaluate(grouped(), calls(%{{"a", "A"} => 1, {"a", "B"} => 1}), committed, nil)

      assert %Outcome{status: :pass, total: 2, baseline_total: 6} = out
      assert out.groups == [group("A", 1, 1, nil, :pass), group("B", 1, nil, nil, :new)]
    end

    test "check_keys/2 names the rule and the first finding key too short for group_by" do
      assert Ceiling.check_keys(grouped(:hard, 1), calls(%{{"a", "A"} => 1})) == :ok
      assert Ceiling.check_keys(rule(), findings(%{"a" => 1})) == :ok

      short = Finding.new(rule: :r, kind: :k, file: "a", key: ["a"], message: "m")

      assert Ceiling.check_keys(grouped(:hard, 1), calls(%{{"a", "A"} => 1}) ++ [short]) ==
               {:error,
                ~s(rule r: group_by: 1 needs finding keys with at least 2 columns, got: ["a"])}
    end

    test "check_keys/2 refuses a group_by a source passed that is not a column index" do
      bad =
        Rule.new(
          name: :r,
          source: __MODULE__,
          policy: :ceiling,
          tier: :hard,
          opts: [group_by: "2"]
        )

      assert Ceiling.check_keys(bad, []) ==
               {:error,
                ~s{rule r: group_by must be a non-negative integer (a key column index), got: "2"}}
    end
  end
end
