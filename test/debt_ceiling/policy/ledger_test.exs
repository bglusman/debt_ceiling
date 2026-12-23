defmodule DebtCeiling.Policy.LedgerTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Finding, Rule}
  alias DebtCeiling.Policy.Ledger

  defp rule(opts \\ [], tier \\ :hard) do
    Rule.new(name: :r, source: SomeSource, policy: :ledger, tier: tier, opts: opts)
  end

  defp finding(fp, fields \\ []) do
    Finding.new(
      [rule: :r, kind: :k, file: "lib/a.ex", message: "m #{fp}", fingerprint: fp] ++ fields
    )
  end

  test "splits new, resolved and existing by fingerprint" do
    head = [finding("a"), finding("b")]
    base = [finding("b"), finding("c")]

    out = Ledger.evaluate(rule(), head, base, nil)

    assert Enum.map(out.new, & &1.fingerprint) == ["a"]
    assert Enum.map(out.resolved, & &1.fingerprint) == ["c"]
    assert Enum.map(out.findings, & &1.fingerprint) == ["a", "b"]
    assert out.total == 2
    assert out.status == :fail
    assert out.policy == :ledger
    assert out.reasons == [:violation]
  end

  test "no new findings passes" do
    out = Ledger.evaluate(rule(), [finding("a")], [finding("a"), finding("b")], nil)
    assert out.status == :pass
    assert out.reasons == []
    assert out.new == []
    assert [%{fingerprint: "b"}] = out.resolved
  end

  test "violation status follows the tier" do
    assert Ledger.evaluate(rule([], :reviewed), [finding("a")], [], nil).status == :review
    assert Ledger.evaluate(rule([], :advisory), [finding("a")], [], nil).status == :pass
  end

  test "changed data is neither new nor a violation, and is noted by count" do
    head = [finding("a", data: %{n: 2})]
    base = [finding("a", data: %{n: 1})]

    out = Ledger.evaluate(rule(), head, base, nil)

    assert out.new == []
    assert out.status == :pass
    assert out.notes == ["1 changed"]
    assert [%{fingerprint: "a", data: %{n: 2}}] = out.changed
  end

  test "changed findings are listed whether or not they count as new" do
    head = [finding("a", data: %{n: 2}), finding("b")]
    base = [finding("a", data: %{n: 1}), finding("b")]

    assert [%{fingerprint: "a"}] =
             Ledger.evaluate(rule(count_changed: true), head, base, nil).changed

    assert Ledger.evaluate(rule(), [finding("b")], base, nil).changed == []
    assert Ledger.evaluate(rule(), head, nil, nil).changed == []
  end

  test "base findings sharing a fingerprint are resolved once" do
    base = [finding("gone", line: 1), finding("gone", line: 2), finding("kept")]

    out = Ledger.evaluate(rule(), [finding("kept")], base, nil)

    assert [%{fingerprint: "gone", line: 1}] = out.resolved
  end

  test "count_changed: true notes changed findings once, inside the new count" do
    head = [finding("a", data: %{n: 2}), finding("b")]
    base = [finding("a", data: %{n: 1})]

    out = Ledger.evaluate(rule(count_changed: true), head, base, nil)

    assert out.notes == ["2 new (including 1 changed)"]
  end

  test "count_changed: true with nothing changed notes plain new" do
    out = Ledger.evaluate(rule(count_changed: true), [finding("a")], [], nil)
    assert out.notes == ["1 new"]
  end

  test "scope :changed with no changed files considers nothing" do
    out =
      Ledger.evaluate(rule(scope: :changed), [finding("a")], [finding("gone")], [])

    assert out.new == []
    assert out.resolved == []
    assert out.findings == []
    assert out.total == 0
  end

  test "head findings sharing a fingerprint are all kept but the split sees it once" do
    head = [finding("dup", line: 1), finding("dup", line: 2)]

    out = Ledger.evaluate(rule(), head, [], nil)

    assert length(out.findings) == 2
    assert out.total == 2
    assert [%{fingerprint: "dup"}] = out.new
    assert out.notes == ["1 new"]
  end

  test "count_changed: true counts changed findings as new" do
    head = [finding("a", data: %{n: 2})]
    base = [finding("a", data: %{n: 1})]

    out = Ledger.evaluate(rule(count_changed: true), head, base, nil)

    assert [%{fingerprint: "a"}] = out.new
    assert out.status == :fail
  end

  test "scope :changed keeps findings whose file is changed" do
    head = [finding("a", file: "lib/a.ex"), finding("b", file: "lib/b.ex")]

    out = Ledger.evaluate(rule(scope: :changed), head, [], ["lib/b.ex"])

    assert Enum.map(out.new, & &1.fingerprint) == ["b"]
    assert out.total == 1
  end

  test "scope :changed keeps findings whose data[:files] intersect" do
    head = [
      finding("a", file: "lib/a.ex", data: %{files: ["lib/x.ex", "lib/y.ex"]}),
      finding("b", file: "lib/b.ex", data: %{files: ["lib/z.ex"]}),
      finding("c", file: "lib/c.ex")
    ]

    out = Ledger.evaluate(rule(scope: :changed), head, [], ["lib/y.ex"])

    assert Enum.map(out.findings, & &1.fingerprint) == ["a"]
  end

  test "scope :changed also filters the base side" do
    head = []
    base = [finding("gone", file: "lib/untouched.ex")]

    out = Ledger.evaluate(rule(scope: :changed), head, base, ["lib/other.ex"])

    assert out.resolved == []
  end

  test "scope :changed without changed_files considers everything" do
    out = Ledger.evaluate(rule(scope: :changed), [finding("a")], [], nil)
    assert length(out.new) == 1
  end

  test "nil base reports everything with no violation and a note" do
    out = Ledger.evaluate(rule(), [finding("a"), finding("b")], nil, nil)

    assert out.status == :pass
    assert out.new == []
    assert out.resolved == []
    assert length(out.findings) == 2
    assert out.total == 2
    assert "no base to compare with: run with --base REF" in out.notes
  end

  test "findings without fingerprints get them assigned on both sides" do
    mk = fn -> Finding.new(rule: :r, kind: :k, file: "lib/a.ex", message: "same 1") end

    out = Ledger.evaluate(rule(), [mk.()], [mk.()], nil)

    assert out.new == []
    assert out.resolved == []
    assert [%{fingerprint: fp}] = out.findings
    assert is_binary(fp)
  end

  test "violation is true when something is new, whatever the tier" do
    assert Ledger.evaluate(rule([], :advisory), [finding("a")], [], nil).violation
    refute Ledger.evaluate(rule(), [finding("a")], [finding("a")], nil).violation
    refute Ledger.evaluate(rule(), [finding("a")], nil, nil).violation
  end
end
