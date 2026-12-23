defmodule DebtCeiling.DeadlinesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Deadlines, Finding, Outcome}
  alias DebtCeiling.Tags.Tag

  @until ~D[2027-06-30]

  defp config(on_due \\ :warn), do: %Config{deadlines: [on_due: on_due]}
  defp tag(fields \\ []), do: struct!(%Tag{target: Old, reason: "r", until: @until}, fields)

  test "a tag is overdue from the day after its date" do
    assert Deadlines.days_overdue(tag(), ~D[2027-06-29]) == nil
    assert Deadlines.days_overdue(tag(), @until) == nil
    assert Deadlines.days_overdue(tag(), ~D[2027-07-01]) == 1
    assert Deadlines.days_overdue(tag(), ~D[2028-06-30]) == 366
    assert Deadlines.days_overdue(tag(until: nil), ~D[2028-06-30]) == nil
  end

  test "the tag's on_due: wins over the config's, both ways" do
    for {tag, config, expected} <- [
          {nil, :warn, :warn},
          {nil, :fail, :fail},
          {:warn, :fail, :warn},
          {:fail, :warn, :fail}
        ] do
      data = Deadlines.data(tag(on_due: tag), config(config), ~D[2027-07-01])
      assert data == %{overdue: %{until: @until, days: 1, reason: "r", on_due: expected}}
    end
  end

  test "a call's data says nothing of a deadline that is not missed" do
    assert Deadlines.data(tag(), config(), @until) == %{}
    assert Deadlines.data(tag(until: nil), config(), @until) == %{}
  end

  defp call(file, caller, callee, tag, config \\ config()) do
    Finding.new(
      rule: :debt_calls,
      kind: :debt_call,
      file: file,
      key: [file, caller, callee],
      message: "m",
      data: Deadlines.data(tag, config, ~D[2027-07-10])
    )
  end

  describe "overdue/1" do
    test "has an entry for each overdue tag: those that fail first, then the oldest" do
      calls = [
        call("lib/b.ex", "B.x/0", "Old.b/0", tag()),
        call("lib/a.ex", "A.x/0", "Old.b/0", tag()),
        call("lib/a.ex", "A.x/0", "Old.b/0", tag()),
        call("lib/a.ex", "A.x/0", "Old.a/0", tag()),
        call("lib/a.ex", "A.x/0", "Old.older/0", tag(until: ~D[2027-01-01])),
        call("lib/a.ex", "A.x/0", "Old.fails/0", tag(on_due: :fail)),
        call("lib/a.ex", "A.x/0", "Old.later/0", tag(until: ~D[2027-07-10]))
      ]

      assert [%{tag: "Old.fails/0", on_due: :fail}, %{tag: "Old.older/0"}, %{tag: "Old.a/0"}, b] =
               Deadlines.overdue([calls])

      assert b == %{
               tag: "Old.b/0",
               until: @until,
               days: 10,
               reason: "r",
               call_sites: 3,
               files: ["lib/a.ex", "lib/b.ex"],
               on_due: :warn
             }

      assert Deadlines.overdue([]) == []
    end

    test "counts a call that two rules count once" do
      a = call("lib/a.ex", "A.x/0", "Old", tag())
      b = call("lib/b.ex", "B.x/0", "Old", tag())

      assert [%{call_sites: 3, files: ["lib/a.ex", "lib/b.ex"]}] =
               Deadlines.overdue([[a, a], [a, b]])
    end
  end

  describe "judge/3" do
    defp outcome(tier, status \\ :pass),
      do: %Outcome{rule: :r, policy: :ceiling, tier: tier, status: status, notes: ["first"]}

    test "fails the rule for an overdue tag with on_due: :fail, whatever the tier" do
      calls = [
        call("lib/a.ex", "A.x/0", "Old.a/0", tag(on_due: :fail)),
        call("lib/b.ex", "A.x/0", "Old.a/0", tag(on_due: :fail)),
        call("lib/b.ex", "A.x/0", "Old.b/0", tag())
      ]

      for tier <- [:hard, :reviewed, :advisory], mode <- [:local, :check] do
        judged = Deadlines.judge(outcome(tier), calls, mode)
        assert judged.status == :fail
        assert judged.notes == ["first", "Old.a/0 is overdue (on_due: :fail)"]
        # It is no rise: the rule's message is not about it.
        refute judged.violation
      end
    end

    test "an update records the counts, so it is only something to review there" do
      calls = [call("lib/a.ex", "A.x/0", "Old.a/0", tag(on_due: :fail))]
      judged = Deadlines.judge(outcome(:hard), calls, :update)
      assert %{status: :review, notes: [_, "Old.a/0 is overdue (on_due: :fail)"]} = judged
      assert Deadlines.judge(outcome(:hard, :fail), calls, :update).status == :fail
    end

    test "changes nothing for a tag that only warns" do
      outcome = outcome(:hard)

      assert Deadlines.judge(outcome, [call("lib/a.ex", "A.x/0", "Old", tag())], :check) ==
               outcome
    end

    test "a deadline that is not valid is never a pass, and fails with on_due: :fail" do
      bad = tag(until: nil, deadline_problems: ["until must be a Date"])

      for {config, mode, status} <- [
            {:warn, :check, :review},
            {:fail, :check, :fail},
            {:fail, :local, :fail},
            {:fail, :update, :review}
          ] do
        calls = [call("lib/a.ex", "A.x/0", "Old", bad, config(config))]
        assert Deadlines.judge(outcome(:advisory), calls, mode).status == status
      end
    end
  end
end
