defmodule DebtCeiling.FindingTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Finding

  doctest DebtCeiling.Finding

  defp finding(overrides \\ []) do
    Finding.new(
      Keyword.merge(
        [rule: :r, kind: :call, file: "lib/a.ex", message: "m", scope: {A, :f, 1}],
        overrides
      )
    )
  end

  test "new/1 defaults key to [file]" do
    assert Finding.new(rule: :r, kind: :call, file: "lib/a.ex", message: "m").key == ["lib/a.ex"]
  end

  test "new/1 keeps an explicit key and defaults data to an empty map" do
    f = finding(key: ["lib/a.ex", "x"])
    assert f.key == ["lib/a.ex", "x"]
    assert f.data == %{}
    assert f.fingerprint == nil
  end

  test "normalize_message/1 replaces numbers" do
    assert Finding.normalize_message("complexity 14 > 9") == "complexity N > N"
  end

  test "fingerprints ignore line numbers" do
    [a] = Finding.assign_fingerprints([finding(line: 3)])
    [b] = Finding.assign_fingerprints([finding(line: 90)])
    assert a.fingerprint == b.fingerprint
  end

  test "fingerprints treat messages that differ only in numbers as the same" do
    [a] = Finding.assign_fingerprints([finding(message: "complexity 14")])
    [b] = Finding.assign_fingerprints([finding(message: "complexity 15")])
    assert a.fingerprint == b.fingerprint
  end

  test "fingerprints separate repeats in one scope and survive reordering of unrelated findings" do
    other = finding(file: "lib/b.ex", message: "other")
    [a, b] = Finding.assign_fingerprints([finding(), finding()])
    refute a.fingerprint == b.fingerprint

    [_, a2, b2] = Finding.assign_fingerprints([other, finding(), finding()])
    [a3, _, b3, _] = Finding.assign_fingerprints([finding(), other, finding(), other])
    assert {a.fingerprint, b.fingerprint} == {a2.fingerprint, b2.fingerprint}
    assert {a.fingerprint, b.fingerprint} == {a3.fingerprint, b3.fingerprint}
  end

  test "a {module, function} scope (no arity) takes part in the fingerprint" do
    [a] = Finding.assign_fingerprints([finding(scope: {Foo, :bar})])
    [b] = Finding.assign_fingerprints([finding(scope: {Foo, :baz})])
    [c] = Finding.assign_fingerprints([finding(scope: {Foo, :bar})])
    refute a.fingerprint == b.fingerprint
    assert a.fingerprint == c.fingerprint
  end

  test "fingerprint is lowercase hex SHA-256" do
    [f] = Finding.assign_fingerprints([finding()])
    assert f.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "findings with an explicit fingerprint are skipped in occurrence counting" do
    [alone] = Finding.assign_fingerprints([finding()])
    [explicit, plain] = Finding.assign_fingerprints([finding(fingerprint: "x"), finding()])
    assert explicit.fingerprint == "x"
    assert plain.fingerprint == alone.fingerprint
  end

  test "an explicit fingerprint is kept" do
    [f] = Finding.assign_fingerprints([finding(fingerprint: "custom")])
    assert f.fingerprint == "custom"
  end
end
