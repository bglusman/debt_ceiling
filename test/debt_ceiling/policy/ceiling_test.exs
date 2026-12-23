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
  end

  test "a count equal to the base total passes" do
    out = Ceiling.evaluate(rule(), findings(%{"a" => 3}), baseline(%{"a" => 3}), 3)
    assert out.status == :pass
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
end
