defmodule DebtCeiling.Policy.SignalTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Finding, Rule}
  alias DebtCeiling.Policy.Signal

  defp rule(tier) do
    Rule.new(name: :s, source: SomeSource, policy: :signal, tier: tier)
  end

  # `violation` is a field of the finding; `data` is the source's own.
  defp finding(violation, data \\ %{}) do
    Finding.new(
      rule: :s,
      kind: :k,
      file: "lib/a.ex",
      message: "m",
      violation: violation,
      data: data
    )
  end

  test "a violating finding fails a hard rule" do
    findings = [finding(true), finding(false), finding(false)]

    out = Signal.evaluate(rule(:hard), findings)

    assert out.status == :fail
    assert out.total == 1
    assert out.findings == findings
    assert out.policy == :signal
    assert out.tier == :hard
    assert out.reasons == [:violation]
  end

  test "tier decides the status of a violation" do
    assert Signal.evaluate(rule(:reviewed), [finding(true)]).status == :review
    assert Signal.evaluate(rule(:advisory), [finding(true)]).status == :pass
  end

  test "no violating finding passes" do
    out = Signal.evaluate(rule(:hard), [finding(false)])
    assert out.status == :pass
    assert out.total == 0
    assert out.reasons == []
  end

  test "no findings passes" do
    out = Signal.evaluate(rule(:hard), [])
    assert out.status == :pass
    assert out.total == 0
  end

  test "only literal true counts as a violation" do
    assert Signal.evaluate(rule(:hard), [finding("yes")]).status == :pass
  end

  test "a violation key in data means nothing" do
    out = Signal.evaluate(rule(:hard), [finding(false, %{violation: true})])
    assert out.status == :pass
    assert out.total == 0
  end

  test "a misspelt field is refused when the finding is built" do
    assert_raise KeyError, fn ->
      Finding.new(rule: :s, kind: :k, file: "lib/a.ex", message: "m", violation?: true)
    end
  end

  test "violation is true when a finding violates, whatever the tier" do
    assert Signal.evaluate(rule(:advisory), [finding(true)]).violation
    refute Signal.evaluate(rule(:advisory), [finding(false)]).violation
  end
end
