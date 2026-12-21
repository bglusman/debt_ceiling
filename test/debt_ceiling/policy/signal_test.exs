defmodule DebtCeiling.Policy.SignalTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Finding, Rule}
  alias DebtCeiling.Policy.Signal

  defp rule(tier) do
    Rule.new(name: :s, source: SomeSource, policy: :signal, tier: tier)
  end

  defp finding(data) do
    Finding.new(rule: :s, kind: :k, file: "lib/a.ex", message: "m", data: data)
  end

  test "a violating finding fails a hard rule" do
    findings = [finding(%{violation: true}), finding(%{violation: false}), finding(%{})]

    out = Signal.evaluate(rule(:hard), findings)

    assert out.status == :fail
    assert out.total == 1
    assert out.findings == findings
    assert out.policy == :signal
    assert out.tier == :hard
  end

  test "tier decides the status of a violation" do
    assert Signal.evaluate(rule(:reviewed), [finding(%{violation: true})]).status == :review
    assert Signal.evaluate(rule(:advisory), [finding(%{violation: true})]).status == :pass
  end

  test "no violating finding passes" do
    out = Signal.evaluate(rule(:hard), [finding(%{violation: false})])
    assert out.status == :pass
    assert out.total == 0
  end

  test "no findings passes" do
    out = Signal.evaluate(rule(:hard), [])
    assert out.status == :pass
    assert out.total == 0
  end

  test "only literal true counts as a violation" do
    assert Signal.evaluate(rule(:hard), [finding(%{violation: "yes"})]).status == :pass
  end

  test "violation is true when a finding violates, whatever the tier" do
    assert Signal.evaluate(rule(:advisory), [finding(%{violation: true})]).violation
    refute Signal.evaluate(rule(:advisory), [finding(%{})]).violation
  end
end
