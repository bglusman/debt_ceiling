defmodule DebtCeiling.DeadlinesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Deadlines, Finding, Outcome}
  alias DebtCeiling.Tags.Tag

  @until ~D[2027-06-30]
  @today ~D[2027-07-10]

  # As written in `.debt_ceiling.exs`: `deadlines: [on_due: on_due]`, or nothing.
  defp config(on_due \\ nil) do
    written = if on_due, do: [deadlines: [on_due: on_due]], else: []
    {:ok, config} = Config.from_keyword(written, "/nowhere")
    config
  end

  defp tag(fields \\ []), do: struct!(%Tag{target: Old, reason: "r", until: @until}, fields)

  test "a tag is overdue from the day after its date" do
    assert Deadlines.days_overdue(tag(), ~D[2027-06-29]) == nil
    assert Deadlines.days_overdue(tag(), @until) == nil
    assert Deadlines.days_overdue(tag(), ~D[2027-07-01]) == 1
    assert Deadlines.days_overdue(tag(), ~D[2028-06-30]) == 366
    assert Deadlines.days_overdue(tag(until: nil), ~D[2028-06-30]) == nil
  end

  test "the tag's on_due: wins over the config's, both ways" do
    for {tag, config, expected, set_in} <- [
          {nil, nil, :warn, :default},
          {nil, :warn, :warn, :deadlines},
          {nil, :fail, :fail, :deadlines},
          {:warn, :fail, :warn, :tag},
          {:fail, :warn, :fail, :tag},
          {:warn, nil, :warn, :tag}
        ] do
      assert Deadlines.tag_data(tag(on_due: tag), config(config), ~D[2027-07-01]) == %{
               overdue: true,
               deadline: %{until: @until, days: 1, reason: "r", on_due: expected, set_in: set_in}
             }
    end

    {:ok, empty} = Config.from_keyword([deadlines: []], "/nowhere")

    assert %{overdue: true, deadline: %{set_in: :default}} =
             Deadlines.tag_data(tag(), empty, @today)
  end

  test "overdue is a boolean on a tag and on a call; the deadline object only on a tag that is" do
    for tag <- [tag(), tag(until: nil)] do
      assert Deadlines.tag_data(tag, config(:fail), @until) == %{overdue: false, deadline: nil}
      assert Deadlines.call_data(tag, @until) == %{overdue: false}
    end

    assert Deadlines.call_data(tag(), @today) == %{overdue: true}
    assert %{overdue: true, deadline: %{days: 10}} = Deadlines.tag_data(tag(), config(), @today)
  end

  test "a dependency's own deadline does not count, nor what is wrong with it" do
    problems = ["until must be a Date"]

    for fields <- [
          [],
          [on_due: :fail],
          [until: nil, problems: problems, deadline_problems: problems]
        ] do
      tag = tag([dependency?: true] ++ fields)
      assert Deadlines.days_overdue(tag, @today) == nil
      assert Deadlines.problems(tag) == []
      assert Deadlines.tag_data(tag, config(:fail), @today) == %{overdue: false, deadline: nil}
      assert Deadlines.call_data(tag, @today) == %{overdue: false}
    end
  end

  # What the source returns for a tag and the files that call it, once for each call.
  defp findings(name, tag, files, config \\ config()) do
    calls =
      for file <- files do
        Finding.new(
          rule: :debt_calls,
          kind: :debt_call,
          file: file,
          key: [file, "A.x/0", name],
          message: "m",
          data: Deadlines.call_data(tag, @today)
        )
      end

    declared =
      Finding.new(
        rule: :debt_calls,
        kind: :debt_tag,
        file: "lib/old.ex",
        line: tag.line,
        key: ["lib/old.ex", "(tag)", name],
        message: "m",
        data:
          Map.merge(
            %{reason: tag.reason, instead: tag.instead, until: tag.until},
            if(files == [],
              do: %{overdue: false, deadline: nil},
              else: Deadlines.tag_data(tag, config, @today)
            )
          )
      )

    [declared | calls]
  end

  describe "overdue/1" do
    test "has an entry for each overdue tag: those that fail first, then the oldest" do
      findings =
        findings("Old.b/0", tag(line: 3), ["lib/b.ex", "lib/a.ex", "lib/a.ex"]) ++
          findings("Old.a/0", tag(), ["lib/a.ex"]) ++
          findings("Old.older/0", tag(until: ~D[2027-01-01]), ["lib/a.ex"]) ++
          findings("Old.fails/0", tag(on_due: :fail), ["lib/a.ex"]) ++
          findings("Old.later/0", tag(until: @today), ["lib/a.ex"]) ++
          findings("Old.paid/0", tag(on_due: :fail), [])

      assert [%{tag: "Old.fails/0", on_due: :fail}, %{tag: "Old.older/0"}, %{tag: "Old.a/0"}, b] =
               Deadlines.overdue([findings])

      assert b == %{
               tag: "Old.b/0",
               tag_file: "lib/old.ex",
               tag_line: 3,
               until: @until,
               days: 10,
               reason: "r",
               instead: nil,
               call_sites: 3,
               files: ["lib/a.ex", "lib/b.ex"],
               on_due: :warn
             }

      assert Deadlines.overdue([]) == []
    end

    test "counts a call that two rules count once" do
      one = findings("Old", tag(), ["lib/a.ex", "lib/a.ex"])
      other = findings("Old", tag(), ["lib/a.ex", "lib/b.ex"])
      none = findings("Old", tag(), [])

      assert [%{call_sites: 3, files: ["lib/a.ex", "lib/b.ex"]}] =
               Deadlines.overdue([one, other, none])
    end
  end

  describe "judge/3" do
    defp outcome(tier, status \\ :pass),
      do: %Outcome{rule: :r, policy: :ceiling, tier: tier, status: status, notes: ["first"]}

    @note "Old.a/0 (lib/old.ex:3) is overdue (on_due: :fail): remove its calls or move until:"

    test "fails the rule for an overdue tag with on_due: :fail, whatever the tier" do
      findings =
        findings("Old.a/0", tag(on_due: :fail, line: 3), ["lib/a.ex", "lib/b.ex"]) ++
          findings("Old.b/0", tag(), ["lib/b.ex"]) ++
          findings("Old.paid/0", tag(on_due: :fail), [])

      # `:review` is what a hard rule's `allow_rise:` makes of a rise: it excuses no overdue tag.
      for tier <- [:hard, :reviewed, :advisory],
          mode <- [:local, :check],
          status <- [:pass, :review] do
        judged = Deadlines.judge(outcome(tier, status), findings, mode)
        assert judged.status == :fail
        assert judged.notes == ["first", @note]
        assert judged.reasons == [:overdue]
        # It is no rise: the rule's message is not about it.
        refute judged.violation
      end
    end

    test "says when the config asked for it, and does without a line" do
      findings = findings("Old.a/0", tag(), ["lib/a.ex"], config(:fail))

      assert Deadlines.judge(outcome(:hard), findings, :check).notes == [
               "first",
               "Old.a/0 (lib/old.ex) is overdue (deadlines: [on_due: :fail]): remove its calls or " <>
                 "move until:"
             ]
    end

    test "an update records the counts, so it is only something to review there" do
      findings = findings("Old.a/0", tag(on_due: :fail, line: 3), ["lib/a.ex"])

      assert %{status: :review, notes: [_, @note]} =
               Deadlines.judge(outcome(:hard), findings, :update)

      assert Deadlines.judge(outcome(:hard, :fail), findings, :update).status == :fail
    end

    test "changes nothing for a tag that only warns" do
      outcome = outcome(:hard)
      assert Deadlines.judge(outcome, findings("Old", tag(), ["lib/a.ex"]), :check) == outcome
    end

    test "a deadline that is not valid is never a pass, and fails with on_due: :fail" do
      problems = ["until must be a Date"]
      bad = tag(until: nil, problems: problems, deadline_problems: problems)

      for {config, mode, status} <- [
            {:warn, :check, :review},
            {:fail, :check, :fail},
            {:fail, :local, :fail},
            {:fail, :update, :review}
          ] do
        judged =
          Deadlines.judge(
            outcome(:advisory),
            findings("Old", bad, ["lib/a.ex"], config(config)),
            mode
          )

        assert judged.status == status
      end

      assert Deadlines.judge(outcome(:hard), findings("Old", bad, []), :check).status == :pass
    end
  end
end
