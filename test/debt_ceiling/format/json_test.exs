defmodule DebtCeiling.Format.JSONTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias DebtCeiling.Format.JSON, as: Fmt
  alias DebtCeiling.{Finding, Outcome, Report}

  defp finding(file, extra) do
    Finding.new(
      [rule: :r, kind: :k, file: file, line: 7, message: "m", fingerprint: "fp"] ++ extra
    )
  end

  defp decode(report), do: report |> Fmt.render() |> Jason.decode!()

  test "round-trips with the documented fields" do
    ledger_new =
      finding("lib/n.ex",
        scope: {Foo.Bar, :baz, 2},
        data: %{count: 3, pair: {1, 2}, name: :x, nested: %{pid: self()}, none: nil}
      )

    ledger_old = finding("lib/o.ex", scope: {Foo, :body})
    kept = finding("lib/k.ex", fingerprint: "fp-k")

    report = %Report{
      root: "/p",
      mode: :check,
      base: %{ref: "origin/main", commit: "abc", mode: :merge_base, behind?: true},
      written: [{:debt, 5, 3}, {:other, nil, 0}],
      lifecycle: %{
        new_rules: [:n],
        removed_rules: [],
        changed_rules: [:c],
        missing_base_baselines: [:m],
        changed_settings: [:deadlines],
        raised_allowances: [:r]
      },
      notes: ["hi"],
      outcomes: [
        %Outcome{
          rule: :r,
          policy: :ledger,
          tier: :reviewed,
          status: :review,
          total: 2,
          findings: [kept, ledger_new],
          new: [ledger_new],
          resolved: [ledger_old],
          notes: ["n1"]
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
          findings: [kept],
          error: "bad"
        }
      ]
    }

    d = decode(report)
    assert d["schema"] == 1
    assert d["mode"] == "check"

    assert d["base"] == %{
             "ref" => "origin/main",
             "commit" => "abc",
             "mode" => "merge_base",
             "behind" => true
           }

    assert d["lifecycle"] == %{
             "new_rules" => ["n"],
             "removed_rules" => [],
             "changed_rules" => ["c"],
             "missing_base_baselines" => ["m"],
             "changed_settings" => ["deadlines"],
             "raised_allowances" => ["r"]
           }

    assert d["written"] == [
             %{"rule" => "debt", "old" => 5, "new" => 3},
             %{"rule" => "other", "old" => nil, "new" => 0}
           ]

    assert d["notes"] == ["hi"]

    [ledger, ceiling] = d["rules"]

    assert Map.keys(ledger) |> Enum.sort() ==
             ~w(allow_rise base_total baseline_total error findings groups name notes policy reasons rose status tier total violation)

    assert ledger["name"] == "r"
    assert ledger["policy"] == "ledger"
    assert ledger["tier"] == "reviewed"
    assert ledger["status"] == "review"
    assert ledger["notes"] == ["n1"]
    assert ledger["reasons"] == []

    states = Map.new(ledger["findings"], &{&1["file"], &1["state"]})
    assert states == %{"lib/k.ex" => "existing", "lib/n.ex" => "new", "lib/o.ex" => "resolved"}

    n = Enum.find(ledger["findings"], &(&1["file"] == "lib/n.ex"))

    assert Map.keys(n) |> Enum.sort() ==
             ~w(count data file fingerprint key kind line message rule scope state violation)

    assert n["count"] == 1
    assert hd(ceiling["findings"])["count"] == 1
    assert n["scope"] == "Foo.Bar.baz/2"
    assert n["key"] == ["lib/n.ex"]
    assert n["data"]["pair"] == "{1, 2}"
    assert n["data"]["name"] == "x"
    assert n["data"]["count"] == 3
    assert n["data"]["none"] == nil
    assert n["data"]["nested"]["pid"] =~ "#PID<"
    assert Enum.find(ledger["findings"], &(&1["file"] == "lib/o.ex"))["scope"] == "Foo (body)"

    assert ceiling["rose"] == [%{"key" => ["lib/a.ex"], "before" => 1, "counted" => 3}]
    assert ceiling["error"] == "bad"
    assert ceiling["base_total"] == 2
    assert hd(ceiling["findings"])["state"] == nil
    assert hd(ceiling["findings"])["scope"] == nil
  end

  test "a finding's count is its own, not 1" do
    outcome = %Outcome{
      rule: :r,
      policy: :ceiling,
      tier: :hard,
      status: :pass,
      total: 42,
      findings: [finding("lib/a.ex", count: 42), finding("lib/b.ex", count: 0)]
    }

    report = decode(%Report{root: "/p", mode: :check, outcomes: [outcome]})
    assert [%{"findings" => findings, "total" => 42}] = report["rules"]
    assert Enum.map(findings, & &1["count"]) == [42, 0]
  end

  test "a rule's allow_rise is reported with whether it was used" do
    outcome = fn allow ->
      %Outcome{rule: :r, policy: :ceiling, tier: :hard, status: :review, allow_rise: allow}
    end

    allow = %{to: 24, reason: "tenant migration", applied: true, left: 4}
    json = %{"to" => 24, "reason" => "tenant migration", "applied" => true, "left" => 4}

    for {given, expected} <- [
          {nil, nil},
          {allow, json},
          {%{allow | applied: false, left: nil}, %{json | "applied" => false, "left" => nil}}
        ] do
      report = decode(%Report{root: "/p", mode: :check, outcomes: [outcome.(given)]})
      assert [%{"allow_rise" => ^expected}] = report["rules"]
    end
  end

  test "an atom key and a string key of the same name are both kept" do
    f = finding("lib/n.ex", data: %{:a => 1, "a" => 2, :b => 3, nested: %{"x" => 1, x: 2}})
    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]

    assert hd(rule["findings"])["data"] == %{
             "a" => 2,
             ":a" => 1,
             "b" => 3,
             "nested" => %{"x" => 1, ":x" => 2}
           }
  end

  test "a ledger finding is new when its fingerprint is among the new ones" do
    new = finding("lib/n.ex", fingerprint: "fp-new")
    same_fp = finding("lib/m.ex", fingerprint: "fp-new")
    old = finding("lib/k.ex", fingerprint: "fp-old")

    o = %Outcome{
      rule: :r,
      policy: :ledger,
      tier: :advisory,
      status: :pass,
      findings: [old, new, same_fp],
      new: [new]
    }

    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]

    assert Map.new(rule["findings"], &{&1["file"], &1["state"]}) ==
             %{"lib/k.ex" => "existing", "lib/n.ex" => "new", "lib/m.ex" => "new"}
  end

  test "a changed ledger finding is \"changed\" unless it counts as new" do
    changed = finding("lib/c.ex", fingerprint: "fp-changed")
    old = finding("lib/k.ex", fingerprint: "fp-old")

    o = %Outcome{
      rule: :r,
      policy: :ledger,
      tier: :advisory,
      status: :pass,
      findings: [old, changed],
      changed: [changed]
    }

    states = fn o ->
      [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]
      Map.new(rule["findings"], &{&1["file"], &1["state"]})
    end

    assert states.(o) == %{"lib/k.ex" => "existing", "lib/c.ex" => "changed"}
    # count_changed: true puts it among the new findings too.
    assert states.(%{o | new: [changed]}) == %{"lib/k.ex" => "existing", "lib/c.ex" => "new"}
  end

  test "overdue debt, with every file" do
    files = for i <- 1..5, do: "lib/#{i}.ex"

    entry = %{
      tag: "MyApp.Pricing.compute/2",
      until: ~D[2027-06-30],
      days: 12,
      reason: "pricing v1",
      instead: "MyApp.Pricing.quote/2",
      call_sites: 9,
      files: files,
      on_due: :fail,
      tag_file: "lib/pricing.ex",
      tag_line: 3
    }

    report = %Report{
      root: "/p",
      mode: :check,
      today: ~D[2027-07-12],
      overdue: [entry, %{entry | reason: nil}]
    }

    expected = %{
      "tag" => "MyApp.Pricing.compute/2",
      "until" => "2027-06-30",
      "days" => 12,
      "reason" => "pricing v1",
      "instead" => "MyApp.Pricing.quote/2",
      "call_sites" => 9,
      "files" => files,
      "on_due" => "fail",
      "tag_file" => "lib/pricing.ex",
      "tag_line" => 3
    }

    assert decode(report)["today"] == "2027-07-12"

    assert decode(report)["overdue"] == [expected, %{expected | "reason" => nil}]
    assert decode(%{report | overdue: []})["overdue"] == []
  end

  test "dates and times in a finding's data are written as ISO 8601" do
    data = %{
      date: ~D[2027-06-30],
      time: ~T[10:20:30],
      naive: ~N[2027-06-30 10:20:30.5],
      utc: ~U[2027-06-30 10:20:30Z]
    }

    # Structs that hold no date or time are shown, never a crash.
    odd = %{
      month: %{data.date | month: 13},
      year: %{data.date | year: "2027"},
      calendar: %{data.date | calendar: Some.Calendar},
      hour: %{data.time | hour: 25},
      microsecond: %{data.time | microsecond: nil},
      naive: %{data.naive | day: 40},
      offset: %{data.utc | utc_offset: nil}
    }

    f = finding("lib/n.ex", data: Map.put(data, :odd, odd))
    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]
    {odd, data} = Map.pop!(hd(rule["findings"])["data"], "odd")

    assert data == %{
             "date" => "2027-06-30",
             "time" => "10:20:30",
             "naive" => "2027-06-30T10:20:30.5",
             "utc" => "2027-06-30T10:20:30Z"
           }

    assert map_size(odd) == 7
    assert Enum.all?(Map.values(odd), &(is_binary(&1) and &1 =~ ~r/[^-0-9:.TZ]/))
  end

  test "nil base and a bare report" do
    d = decode(%Report{root: "/p", mode: :local})
    assert d["base"] == nil
    assert d["today"] == nil
    assert d["rules"] == []
    assert d["written"] == []
  end

  test "output is deterministic" do
    f = finding("lib/n.ex", data: %{b: 1, a: 2, c: %{z: 1, y: 2}})
    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    report = %Report{root: "/p", mode: :local, outcomes: [o]}
    assert Fmt.render(report) == Fmt.render(report)
    assert Fmt.render(report) =~ ~s("data":{"a":2,"b":1,"c":{"y":2,"z":1}})
  end

  test "non-UTF-8 binaries are rendered with inspect" do
    f =
      finding(<<255>>,
        key: [<<255>>],
        message: <<255>>,
        data: %{<<255>> => <<254>>, ok: [<<255>>]}
      )

    o = %Outcome{
      rule: :r,
      policy: :signal,
      tier: :advisory,
      status: :pass,
      findings: [f],
      violation: true,
      rose: [{[<<255>>], 0, 1}],
      notes: [<<255>>],
      error: <<255>>
    }

    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]
    [d] = rule["findings"]
    assert d["file"] == "<<255>>"
    assert d["key"] == ["<<255>>"]
    assert d["message"] == "<<255>>"
    assert d["data"] == %{"<<255>>" => "<<254>>", "ok" => ["<<255>>"]}
    assert rule["notes"] == ["<<255>>"]
    assert rule["error"] == "<<255>>"
    assert hd(rule["rose"])["key"] == ["<<255>>"]
    assert rule["violation"] == true
  end

  test "a rule's reasons and a finding's verdict and scope" do
    f = finding("lib/a.ex", violation: true, scope: {Foo, :bar})

    o = %Outcome{
      rule: :debt,
      policy: :signal,
      tier: :hard,
      status: :fail,
      reasons: [:rise, :overdue, :violation],
      findings: [f]
    }

    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]

    assert rule["reasons"] == ["rise", "overdue", "violation"]
    assert [%{"violation" => true, "scope" => "Foo.bar"}] = rule["findings"]

    # A function name that is no identifier is quoted, as Elixir writes it.
    odd = finding("lib/a.ex", scope: {Foo, :"odd name", 1})

    [rule] =
      decode(%Report{root: "/p", mode: :local, outcomes: [%{o | findings: [odd]}]})["rules"]

    assert [%{"scope" => ~s(Foo."odd name"/1)}] = rule["findings"]
  end

  test "a grouped ceiling's groups, with a group the base lacks as base: \"missing\"" do
    o = %Outcome{
      rule: :debt,
      policy: :ceiling,
      tier: :hard,
      status: :pass,
      total: 3,
      groups: [
        %{group: "A", total: 1, baseline_total: 1, base_total: 1, base: :known, status: :pass},
        %{
          group: "B",
          total: 2,
          baseline_total: nil,
          base_total: nil,
          base: :missing,
          status: :new
        },
        %{
          group: "C",
          total: 0,
          baseline_total: 2,
          base_total: nil,
          base: :unknown,
          status: :gone
        }
      ]
    }

    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]

    assert rule["groups"] == [
             %{
               "group" => "A",
               "total" => 1,
               "baseline_total" => 1,
               "base_total" => 1,
               "base" => "known",
               "status" => "pass"
             },
             %{
               "group" => "B",
               "total" => 2,
               "baseline_total" => nil,
               "base_total" => nil,
               "base" => "missing",
               "status" => "new"
             },
             %{
               "group" => "C",
               "total" => 0,
               "baseline_total" => 2,
               "base_total" => nil,
               "base" => "unknown",
               "status" => "gone"
             }
           ]

    [ungrouped] =
      decode(%Report{root: "/p", mode: :local, outcomes: [%{o | groups: []}]})["rules"]

    assert ungrouped["groups"] == []
  end

  test "escapes only what JSON requires, and writes every scalar" do
    f =
      finding("lib/n.ex",
        data: %{
          text: "q\" b\\ n\n r\r t\t nul\0 esc\e del\d é 🎉 /",
          float: 1.5,
          big: 1.0e30,
          neg: -3,
          yes: true,
          empty: [%{}, []]
        }
      )

    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    report = %Report{root: "/p", mode: :local, outcomes: [o]}

    assert Fmt.render(report) =~
             ~S("text":"q\" b\\ n\n r\r t\t nul\u0000 esc\u001b del) <> "\d é 🎉 /\""

    [%{"findings" => [d]}] = decode(report)["rules"]

    assert d["data"] == %{
             "text" => "q\" b\\ n\n r\r t\t nul\0 esc\e del\d é 🎉 /",
             "float" => 1.5,
             "big" => 1.0e30,
             "neg" => -3,
             "yes" => true,
             "empty" => [%{}, []]
           }
  end

  test "a fingerprint or a note that is not UTF-8 is rendered with inspect too" do
    f = finding("lib/n.ex", fingerprint: <<158, 1>>)
    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    d = decode(%Report{root: "/p", mode: :local, outcomes: [o], notes: [<<255>>]})

    assert d["notes"] == ["<<255>>"]
    assert [%{"findings" => [%{"fingerprint" => "<<158, 1>>"}]}] = d["rules"]
  end

  test "keys whose names collide are all kept" do
    data = %{1 => "int", "1" => "str", :a => 1, "a" => 2, ":a" => 3}
    f = finding("lib/n.ex", data: data)
    o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
    [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]

    assert hd(rule["findings"])["data"] ==
             %{"1" => "str", ":1" => "int", "a" => 2, ":a" => 3, "::a" => 1}
  end

  property "any JSON value in a finding's data survives a JSON parser" do
    scalar =
      one_of([string(:utf8), string(0..127), integer(), float(), boolean(), constant(nil)])

    # Not `map_of/2`: it gives up when a small size yields too few distinct keys.
    object = fn value -> {string(:utf8), value} |> list_of() |> map(&Map.new/1) end
    value = tree(scalar, fn inner -> one_of([list_of(inner), object.(inner)]) end)

    check all(data <- object.(value)) do
      f = finding("lib/n.ex", data: data)
      o = %Outcome{rule: :r, policy: :signal, tier: :advisory, status: :pass, findings: [f]}
      [rule] = decode(%Report{root: "/p", mode: :local, outcomes: [o]})["rules"]
      assert hd(rule["findings"])["data"] == data
    end
  end
end
