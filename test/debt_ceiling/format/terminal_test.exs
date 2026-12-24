defmodule DebtCeiling.Format.TerminalTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Format.Terminal
  alias DebtCeiling.{Finding, Outcome, Report, Rule}

  defp rule(name, policy, message) do
    Rule.new(
      name: name,
      source: DebtCeiling.Test.StubSource,
      policy: policy,
      tier: :hard,
      opts: [message: message]
    )
  end

  defp finding(rule, file, message, extra \\ []) do
    Finding.new([rule: rule, kind: :k, file: file, line: 3, message: message] ++ extra)
  end

  defp report(extra \\ []) do
    rules =
      Map.new(
        [
          rule(:aaa_pass, :ceiling, "pass msg"),
          rule(:debt, :ceiling, "Do not add debt."),
          rule(:rev, :ledger, "Review these."),
          rule(:zzz_pass, :signal, "z msg")
        ],
        &{&1.name, &1}
      )

    outcomes = [
      %Outcome{rule: :zzz_pass, policy: :signal, tier: :advisory, status: :pass, total: 0},
      %Outcome{
        rule: :aaa_pass,
        policy: :ceiling,
        tier: :hard,
        status: :pass,
        total: 2,
        baseline_total: 2
      },
      %Outcome{
        rule: :rev,
        policy: :ledger,
        tier: :reviewed,
        status: :review,
        violation: true,
        new: [finding(:rev, "lib/n.ex", "added thing")],
        resolved: [finding(:rev, "lib/r.ex", "gone thing")]
      },
      %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        total: 5,
        baseline_total: 3,
        base_total: 2,
        rose: [{["lib/a.ex"], 1, 3}],
        violation: true,
        reasons: [:rise]
      }
    ]

    struct!(
      Report,
      Keyword.merge(
        [
          root: "/p",
          mode: :local,
          outcomes: outcomes,
          rules: rules,
          lifecycle: %{
            new_rules: [:fresh],
            removed_rules: [:old],
            changed_rules: [:chg],
            missing_base_baselines: [:lost],
            changed_settings: [:deadlines, :strict],
            raised_allowances: [:debt]
          }
        ],
        extra
      )
    )
  end

  defp text(report, opts \\ [ansi: false]),
    do: report |> Terminal.render(opts) |> IO.chardata_to_string()

  test "lifecycle first, then fail, review, pass by rule name" do
    out = text(report())

    positions =
      for s <- ["fresh", "debt:", "rev:", "aaa_pass:", "zzz_pass:"],
          do: :binary.match(out, s) |> elem(0)

    assert positions == Enum.sort(positions)
    assert out =~ "Removed rules: old\n"
    assert out =~ "Changed rules: chg\n"
    assert out =~ "Rules with no baseline on the base branch: lost\n"
    assert out =~ "Changed settings (they apply to the rules on debt tags): deadlines, strict\n"
    assert out =~ "Rules that now allow a rise (allow_rise: is new or higher): debt\n"
  end

  test "a lifecycle without missing base baselines renders without that line" do
    out = text(report(lifecycle: %{new_rules: [:fresh], removed_rules: [], changed_rules: []}))
    assert out =~ "New rules: fresh\n"
    refute out =~ "no baseline on the base branch"
  end

  test "a failing ceiling shows counts, risen keys and the message" do
    out = text(report())
    assert out =~ "debt: 5 (baseline 3, base 2)"
    assert out =~ "lib/a.ex: 1 -> 3"
    assert out =~ "Do not add debt."
  end

  test "a failed rise says what to do, once, at the end" do
    out = text(report())

    footer =
      "Remove what was added. If the rise is agreed, mix help debt_ceiling.update says how to land it.\n"

    assert String.ends_with?(out, footer)
    assert length(String.split(out, "mix help debt_ceiling.update")) == 2

    # Not for a rise that passes (an advisory rule), a fall that was not committed or an update.
    [debt] = Enum.filter(report().outcomes, &(&1.rule == :debt))
    refute text(report(outcomes: [%{debt | status: :pass}])) =~ "mix help"
    refute text(report(outcomes: [%{debt | reasons: [:uncommitted_fall]}])) =~ "mix help"
    refute text(report(mode: :update)) =~ "mix help"

    # A reviewed rule's rise over its file has the next step in its own note.
    refute text(report(outcomes: [%{debt | reasons: [:rise, :uncommitted_rise]}])) =~ "mix help"
  end

  test "baseline without base omits the base clause" do
    assert text(report()) =~ "aaa_pass: 2 (baseline 2)\n"
  end

  test "ledger shows new then resolved findings" do
    out = text(report())
    {n, _} = :binary.match(out, "lib/n.ex")
    {r, _} = :binary.match(out, "lib/r.ex")
    assert n < r
    assert out =~ "Review these."
  end

  test "passing outcomes omit the message and risen keys" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :pass,
      total: 3,
      baseline_total: 3,
      rose: [{["x"], 0, 1}]
    }

    out = text(report(outcomes: [o]))
    refute out =~ "Do not add debt."
    refute out =~ "x: 0 -> 1"
  end

  test "an advisory rise note shows the risen keys" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :advisory,
      status: :pass,
      total: 4,
      baseline_total: 3,
      rose: [{["x"], 0, 1}],
      notes: ["rose from 3 to 4 against the committed baseline"],
      violation: true
    }

    out = text(report(outcomes: [o]))
    assert out =~ "x: 0 -> 1"
    assert out =~ "rose from 3 to 4"
  end

  test "a failure that is not a violation omits the message and risen keys" do
    failures = [
      %Outcome{rule: :debt, policy: :ceiling, tier: :hard, status: :fail, error: "source broke"},
      %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        total: 2,
        baseline_total: 3,
        rose: [{["x"], 0, 1}],
        notes: ["uncommitted fall: run mix debt_ceiling and commit .debt_ceiling/debt.txt"]
      },
      %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        total: 2,
        notes: ["no committed baseline: run mix debt_ceiling and commit .debt_ceiling/debt.txt"]
      },
      %Outcome{rule: :rev, policy: :ledger, tier: :reviewed, status: :review, error: "bad"}
    ]

    for o <- failures do
      out = text(report(outcomes: [o]))
      refute out =~ "Do not add debt."
      refute out =~ "Review these."
      refute out =~ "x: 0 -> 1"
    end
  end

  test "errors keep their text, on one line" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      error: "boom: bad\nsecond line"
    }

    out = text(report(outcomes: [o]))
    assert out =~ "boom: bad\\nsecond line"
  end

  test "report notes are shown, written lines are not" do
    out = text(report(notes: ["branch is behind"], written: [{:debt, 5, 3}]))
    assert out =~ "branch is behind"
    refute out =~ "Updated"
  end

  test "a report note with a newline or escape stays on one line" do
    out = text(report(notes: ["a\nb\e[31m"]))
    refute out =~ "\e"
    assert out =~ "Note: a\\nb\\x1B[31m"
  end

  test "counts say 1 finding, and a signal rule says how many are over the limit" do
    ledger = %Outcome{rule: :rev, policy: :ledger, tier: :reviewed, status: :pass, total: 1}

    signal = %Outcome{
      rule: :zzz_pass,
      policy: :signal,
      tier: :advisory,
      status: :fail,
      total: 3,
      findings: [
        finding(:zzz_pass, "a.ex", "m", violation: true),
        finding(:zzz_pass, "b.ex", "m"),
        finding(:zzz_pass, "c.ex", "m")
      ]
    }

    out = text(report(outcomes: [ledger, signal]))
    assert out =~ "1 finding (0 new, 0 resolved)"
    refute out =~ "1 findings"
    assert out =~ "3 findings, 1 over the limit"
  end

  test "newlines and control characters in finding text stay on one line" do
    o = %Outcome{
      rule: :rev,
      policy: :ledger,
      tier: :reviewed,
      status: :review,
      new: [finding(:rev, "lib/n.ex", "a\nb\e[31mc")]
    }

    out = text(report(outcomes: [o]))
    assert out =~ "a\\nb"
    refute out =~ "\e"
  end

  test "ansi only when enabled" do
    refute text(report(), ansi: false) =~ "\e["
    assert text(report(), ansi: true) =~ "\e["
  end

  test "a coloured label ends with one reset" do
    out = text(report(), ansi: true)
    assert out =~ "\e[31mFAIL\e[0m debt:"
    refute out =~ "\e[0m\e[0m"
  end

  test "an empty report renders" do
    assert text(%Report{root: "/p", mode: :local}) =~ "No rules"
  end

  test "risen keys show for a violation on an advisory rule, via the violation flag" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :advisory,
      status: :pass,
      total: 4,
      baseline_total: 3,
      rose: [{["x"], 0, 1}],
      violation: true
    }

    assert text(report(outcomes: [o])) =~ "x: 0 -> 1"
  end

  test "notes, keys and errors are escaped to one line" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      total: 2,
      baseline_total: 1,
      rose: [{["a\nb\e[31m"], 0, 1}],
      notes: ["n\nm\e[0m"],
      error: "e\nf\e[1m",
      violation: true
    }

    out = text(report(outcomes: [o]))
    refute out =~ "\e"
    assert out =~ "a\\nb\\x1B[31m: 0 -> 1"
    assert out =~ "note: n\\nm\\x1B[0m"
    assert out =~ "error: e\\nf\\x1B[1m"
  end

  test "a risen call written in a template names the file and line it is written in" do
    f =
      finding(:debt, "lib/orders.ex", "calls X",
        line: nil,
        key: ["lib/orders.ex", "Shop.Pricing.round/1"],
        data: %{at: %{file: "lib/orders.eex", line: 4}}
      )

    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      total: 1,
      baseline_total: 0,
      rose: [{["lib/orders.ex", "Shop.Pricing.round/1"], 0, 1}],
      findings: [f],
      violation: true
    }

    assert text(report(outcomes: [o])) =~
             "lib/orders.ex Shop.Pricing.round/1: 0 -> 1 (at lib/orders.eex:4)"
  end

  test "a risen file names the lines counted in it, at most ten" do
    at = fn file, line, key -> finding(:debt, file, "m", key: key) |> Map.put(:line, line) end

    render = fn findings, rose ->
      o = %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        violation: true,
        total: length(findings),
        findings: findings,
        rose: rose
      }

      Terminal.render(%Report{root: "/p", mode: :check, outcomes: [o]}, ansi: false)
      |> IO.iodata_to_binary()
    end

    one = at.("lib/a.ex", 7, ["lib/a.ex"])
    other = at.("lib/b.ex", 9, ["lib/b.ex"])
    assert render.([one, other], [{["lib/a.ex"], 0, 1}]) =~ "\n  lib/a.ex: 0 -> 1 (line 7)\n"

    # Sorted, each line once.
    many = for line <- [30, 4, 4, 17], do: at.("lib/a.ex", line, ["lib/a.ex"])
    assert render.(many, [{["lib/a.ex"], 1, 4}]) =~ "\n  lib/a.ex: 1 -> 4 (lines 4, 17, 30)\n"

    lots = for line <- 1..12, do: at.("lib/a.ex", line, ["lib/a.ex"])

    assert render.(lots, [{["lib/a.ex"], 1, 12}]) =~
             "\n  lib/a.ex: 1 -> 12 (lines 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 and 2 more)\n"

    # A row of two columns has the lines of its own findings only.
    a = at.("lib/a.ex", 3, ["lib/a.ex", "A"])
    b = at.("lib/a.ex", 5, ["lib/a.ex", "B"])
    assert render.([a, b], [{["lib/a.ex", "B"], 0, 1}]) =~ "\n  lib/a.ex B: 0 -> 1 (line 5)\n"

    # No lines when the finding has none, or when the key does not say which file they are in.
    assert render.([at.("lib/a.ex", nil, ["lib/a.ex"])], [{["lib/a.ex"], 0, 1}]) =~
             "\n  lib/a.ex: 0 -> 1\n"

    assert render.([at.("lib/a.ex", 3, ["cycle"])], [{["cycle"], 0, 1}]) =~ "\n  cycle: 0 -> 1\n"
  end

  test "findings of a measuring rule are not shown as the total" do
    measured = fn line, count ->
      finding(:debt, "lib/a.ex", "m", key: ["lib/a.ex"], count: count) |> Map.put(:line, line)
    end

    render = fn findings, rose ->
      o = %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        violation: true,
        total: Enum.sum(Enum.map(findings, & &1.count)),
        findings: findings,
        rose: rose
      }

      Terminal.render(%Report{root: "/p", mode: :check, outcomes: [o]}, ansi: false)
      |> IO.iodata_to_binary()
    end

    # Two findings, 130 over the limit: the row says 130, the findings say they are two.
    out = render.([measured.(3, 100), measured.(40, 30)], [{["lib/a.ex"], 20, 130}])
    assert out =~ "\n  lib/a.ex: 20 -> 130 (2 findings, lines 3, 40)\n"
    assert out =~ "FAIL debt: 130"

    # Findings that each count 1 read as before.
    assert render.([measured.(3, 1), measured.(40, 1)], [{["lib/a.ex"], 0, 2}]) =~
             "\n  lib/a.ex: 0 -> 2 (lines 3, 40)\n"

    assert render.([measured.(nil, 5)], [{["lib/a.ex"], 0, 5}]) =~
             "\n  lib/a.ex: 0 -> 5 (1 finding)\n"
  end

  test "a rule's message keeps the author's lines, indented under the rule, and escapes the rest" do
    message = "Read config through Settings.\n\n  See the guide.\e[31m\n"

    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      violation: true,
      total: 2
    }

    out =
      Terminal.render(%{report() | outcomes: [o], rules: %{debt: rule(:debt, :ceiling, message)}},
        ansi: false
      )
      |> IO.iodata_to_binary()

    assert out =~ "\n  Read config through Settings.\n\n    See the guide.\\x1B[31m\n"
    refute out =~ "\\n"
  end

  test "text from outside the config cannot start a line of its own" do
    forged = "x\nFAIL forged: 0"

    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      total: 1,
      error: forged,
      notes: [forged],
      violation: true,
      rose: [{[forged], 0, 1}]
    }

    out =
      Terminal.render(
        %{report() | outcomes: [o], notes: [forged], lifecycle: %{new_rules: [:"a\nb"]}},
        ansi: false
      )
      |> IO.iodata_to_binary()

    refute out =~ "\nFAIL forged"
    refute out =~ "\na\nb"
  end

  describe "no text of a scanned file is a command for a CI" do
    @hostile [
      "::error title=forged::boom.md",
      "  ::warning::x",
      "lib/a ##[error]forged",
      "lib/ctl\u0085\u2028\u2029\u202E\u2066.ex"
    ]

    # What GitHub's runner would take: a line that starts with `::` once its start is trimmed, or has
    # `##[` anywhere; and what moves or hides text in a terminal.
    defp commands?(out) do
      Enum.any?(String.split(out, "\n"), &(String.trim_leading(&1) =~ ~r/^::|##\[/)) or
        out =~ ~r/[\x{80}-\x{9f}\x{2028}\x{2029}\x{202a}-\x{202e}\x{2066}-\x{2069}]/u
    end

    test "in file names, keys, groups, findings, notes and errors" do
      for bad <- @hostile do
        o = %Outcome{
          rule: :debt,
          policy: :ceiling,
          tier: :hard,
          status: :fail,
          total: 5,
          baseline_total: 3,
          violation: true,
          error: bad,
          notes: [bad],
          rose: [{[bad], 1, 3}, {["lib/a.ex", "x"], 1, 3}],
          groups: [%{group: bad, status: :rose, total: 2, baseline_total: 1, base_total: 1}],
          findings: [
            finding(:debt, "lib/a.ex", bad,
              key: ["lib/a.ex", "x"],
              data: %{at: %{file: bad, line: 2}}
            )
          ],
          new: [finding(:debt, bad, bad)]
        }

        out =
          text(%{report() | outcomes: [o], notes: [bad], lifecycle: %{new_rules: [:"#{bad}"]}})

        refute commands?(out), "printed as it is: #{inspect(bad)}\n#{out}"
      end
    end

    test "in an author's message, too" do
      message = "::error::mine\n##[error]mine\n  ::x"

      o = %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        total: 5,
        violation: true
      }

      out = text(%{report() | outcomes: [o], rules: %{debt: rule(:debt, :ceiling, message)}})
      refute commands?(out)
      assert out =~ "\\::error::mine"
    end
  end

  test "a finding whose message is the rule's own leaves it to the rule's line" do
    render = fn violation ->
      o = %Outcome{
        rule: :rev,
        policy: :ledger,
        tier: :reviewed,
        status: if(violation, do: :review, else: :pass),
        violation: violation,
        new:
          if(violation,
            do: [finding(:rev, "lib/n.ex", "Review these."), finding(:rev, "lib/m.ex", "own")],
            else: []
          ),
        resolved: [finding(:rev, "lib/o.ex", "Review these.")]
      }

      Terminal.render(%{report() | outcomes: [o]}, ansi: false) |> IO.iodata_to_binary()
    end

    out = render.(true)
    assert out =~ "\n  + lib/n.ex:3\n"
    assert out =~ "\n  + lib/m.ex:3 own\n"
    assert out =~ "\n  - lib/o.ex:3\n"
    assert out =~ "\n  Review these.\n"

    # Without a violation the rule's line is not printed, so the finding keeps its message.
    assert render.(false) =~ "\n  - lib/o.ex:3 Review these.\n"
  end

  describe "overdue debt" do
    defp overdue(extra \\ []) do
      Map.merge(
        %{
          tag: "MyApp.Pricing.compute/2",
          until: ~D[2027-06-30],
          days: 12,
          reason: "pricing v1",
          instead: nil,
          call_sites: 3,
          files: ["lib/a.ex", "lib/b.ex"],
          on_due: :warn,
          tag_file: "lib/pricing.ex",
          tag_line: 3
        },
        Map.new(extra)
      )
    end

    test "comes before everything else, one line for each tag" do
      entries = [
        overdue(),
        overdue(tag: "MyApp.Old", days: 1, call_sites: 1, files: ["lib/c.ex"], reason: nil)
      ]

      out = text(report(overdue: entries, notes: ["a note"]))

      assert String.starts_with?(out, """
             Overdue debt
               MyApp.Pricing.compute/2 was due 2027-06-30 (12 days ago): pricing v1. 3 call sites in lib/a.ex, lib/b.ex.
               MyApp.Old was due 2027-06-30 (1 day ago): no reason given. 1 call site in lib/c.ex.

             New rules: fresh
             """)

      assert out =~ "Note: a note"
    end

    test "ends with what to use instead, after the failing mark" do
      entries = [
        overdue(instead: "MyApp.Pricing.quote/2"),
        overdue(on_due: :fail, days: 1, instead: "MyApp.Pricing.quote/2\n")
      ]

      out = text(report(overdue: entries, mode: :check))

      assert out =~
               "(12 days ago): pricing v1. 3 call sites in lib/a.ex, lib/b.ex. Use MyApp.Pricing.quote/2.\n"

      assert out =~
               "(1 day ago): pricing v1. 3 call sites in lib/a.ex, lib/b.ex. Fails the run. Use MyApp.Pricing.quote/2.\n"
    end

    test "is not there without an overdue tag" do
      refute text(report()) =~ "Overdue"
      assert String.starts_with?(text(report()), "New rules: fresh\n")
    end

    test "names three files at most, and keeps to its line" do
      files = for i <- 1..5, do: "lib/#{i}.ex"
      entry = overdue(files: files, call_sites: 9, reason: "old\n  adapter\e[31m.\n")

      assert text(report(overdue: [entry])) =~
               "ago): old adapter\\x1B[31m. 9 call sites in lib/1.ex, lib/2.ex, lib/3.ex and 2 more.\n"
    end

    test "says which one fails the run, unless it is an update" do
      entries = [overdue(on_due: :fail, days: 1), overdue(reason: "Use the new one!")]

      assert String.starts_with?(text(report(overdue: entries, mode: :check)), """
             Overdue debt
               MyApp.Pricing.compute/2 was due 2027-06-30 (1 day ago): pricing v1. 3 call sites in lib/a.ex, lib/b.ex. Fails the run.
               MyApp.Pricing.compute/2 was due 2027-06-30 (12 days ago): Use the new one! 3 call sites in lib/a.ex, lib/b.ex.
             """)

      update = report(overdue: entries, mode: :update)
      refute text(update) =~ "Fails the run."
      assert String.starts_with?(text(update, ansi: true), "\e[33mOverdue debt")
    end

    test "its heading is red when a tag fails the run, else yellow" do
      warn = text(report(overdue: [overdue()]), ansi: true)
      assert String.starts_with?(warn, "\e[33mOverdue debt\e[0m\n")

      fail = text(report(overdue: [overdue(), overdue(on_due: :fail)]), ansi: true)
      assert String.starts_with?(fail, "\e[31mOverdue debt\e[0m\n")
    end
  end

  test "a grouped ceiling lists only the groups that rose or are new" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :fail,
      total: 9,
      baseline_total: 7,
      base_total: 6,
      violation: true,
      rose: [{["lib/a.ex", "B"], 1, 2}],
      groups: [
        %{group: "A", total: 1, baseline_total: 2, base_total: 2, status: :pass},
        %{group: "B", total: 2, baseline_total: 1, base_total: 1, status: :rose},
        %{group: "C", total: 6, baseline_total: 4, base_total: nil, base: :missing, status: :new},
        %{group: "D", total: 0, baseline_total: nil, base_total: 3, status: :pass}
      ]
    }

    notes = ["new C: 6", "new rule: 9", "B rose from 1 to 2 against the base branch"]

    o = %{
      o
      | notes: notes,
        group_notes: ["new C: 6", "B rose from 1 to 2 against the base branch"]
    }

    out = text(report(outcomes: [o]))
    assert out =~ "\n  rose B: 2 (baseline 1, base 1)\n"
    # The group line says it; the note stays in the JSON.
    refute out =~ "note: new C: 6"
    refute out =~ "note: B rose"
    assert out =~ "note: new rule: 9"
    assert out =~ "\n  new C: 6 (baseline 4)\n"
    refute out =~ " A: "
    refute out =~ " D: "
  end

  test "a debt tag's group says why it is debt and what to use" do
    tag = fn instead ->
      finding(:debt, "lib/pricing.ex", "tagged",
        kind: :debt_tag,
        key: ["lib/pricing.ex", "(tag)", "MyApp.Pricing.compute/2"],
        data: %{reason: "pricing v1\n", instead: instead, until: nil, overdue: false}
      )
    end

    o = fn instead ->
      %Outcome{
        rule: :debt,
        policy: :ceiling,
        tier: :hard,
        status: :fail,
        total: 4,
        baseline_total: 2,
        violation: true,
        findings: [tag.(instead)],
        groups: [
          %{
            group: "MyApp.Pricing.compute/2",
            total: 4,
            baseline_total: 2,
            base_total: nil,
            base: :unknown,
            status: :rose
          },
          %{
            group: "Other.f/0",
            total: 1,
            baseline_total: 0,
            base_total: nil,
            base: :unknown,
            status: :rose
          }
        ],
        notes: ["MyApp.Pricing.compute/2 rose from 2 to 4 against the committed baseline"],
        group_notes: ["MyApp.Pricing.compute/2 rose from 2 to 4 against the committed baseline"]
      }
    end

    out = text(report(outcomes: [o.("MyApp.Pricing.quote/2")]))

    assert out =~
             "\n  rose MyApp.Pricing.compute/2: 4 (baseline 2): pricing v1. Use MyApp.Pricing.quote/2.\n"

    refute out =~ "note: MyApp.Pricing.compute/2 rose"
    # A group that is no tag's has nothing to add.
    assert out =~ "\n  rose Other.f/0: 1 (baseline 0)\n"

    assert text(report(outcomes: [o.(nil)])) =~
             "(baseline 2): pricing v1.\n"
  end
end
