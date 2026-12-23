defmodule DebtCeiling.Compiler.NewCallsTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Join}
  alias DebtCeiling.Compiler.NewCalls
  alias DebtCeiling.Tags.Tag

  defp site(file, fun, line, target \\ Old) do
    %{
      caller: {A, fun, 0},
      callee_tag: %Tag{target: target, reason: "r"},
      file: file,
      line: line,
      at: nil,
      via_macro: false
    }
  end

  defp baseline(rows), do: %Baseline{rule: :debt_calls, rows: Map.new(rows)}

  defp judge(sites, committed, more \\ []) do
    project = %{sites: sites, waiting: [], uncompiled: [], unsure: [], late: %{}}
    NewCalls.judge(sites, committed, fn _tags -> Map.merge(project, Map.new(more)) end)
  end

  test "a call without a row is new; a call its row covers is known" do
    known = site("lib/a.ex", :known, 3)
    new = site("lib/a.ex", :new, 5)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 0}, {["lib/a.ex", "A.known/0", "Old"], 1}])

    assert %{new: [entry], known: [^known], unset: []} = judge([known, new], committed)

    assert entry == %{
             tag: new.callee_tag,
             sites: [new],
             ceiling: 1,
             assumed: 0,
             verdict: {:rises, 2}
           }
  end

  test "one more call than the row has is new" do
    sites = for line <- [3, 4, 5], do: site("lib/a.ex", :run, line)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 0}, {["lib/a.ex", "A.run/0", "Old"], 2}])

    assert %{new: [%{sites: [%{line: 5}], ceiling: 2, verdict: {:rises, 3}}], known: [_, _]} =
             judge(sites, committed)
  end

  test "a moved call is new at its place but does not raise the ceiling" do
    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 0}, {["lib/a.ex", "A.before/0", "Old"], 1}])

    assert %{new: [%{verdict: :holds}]} = judge([site("lib/a.ex", :renamed, 3)], committed)
  end

  describe "while something is still to be compiled" do
    @committed [{["lib/old.ex", "(tag)", "Old"], 0}, {["lib/b.ex", "A.run/0", "Old"], 1}]

    defp entry(sites, more) do
      assert %{new: [entry]} = judge(sites, baseline(@committed), more)
      entry
    end

    test "a call that is no rise yet is undecided, not a move" do
      new = [site("lib/a.ex", :new, 3)]
      entry = entry(new, waiting: ["lib/c.ex", "lib/b.ex"], unsure: ["lib/d.ex"])
      assert entry.verdict == {:undecided, ["lib/b.ex", "lib/c.ex"]}
      refute NewCalls.final?(entry)
      refute NewCalls.rise?(entry)
    end

    test "a rise by the current records alone is a rise, by at least that much" do
      new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :new, 4)]
      entry = entry(new, waiting: ["lib/b.ex"])
      assert entry.verdict == {:rises_at_least, 2}
      assert NewCalls.final?(entry)
      assert NewCalls.rise?(entry)
    end

    test "a call of a tag that may be gone is undecided, whatever the total" do
      new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :new, 4)]
      assert entry(new, late: %{"Old" => "lib/old.ex"}).verdict == {:undecided, ["lib/old.ex"]}
      assert entry(new, late: %{"Other" => "lib/other.ex"}).verdict == {:rises, 2}
    end
  end

  test "the baseline rows of files not compiled in this environment count, not their tags' rows" do
    committed =
      baseline([
        {["test/support/old.ex", "(tag)", "Old"], 0},
        {["test/support/old.ex", "A.x/0", "Old"], 2},
        {["test/support/old.ex", "A.y/0", "Other"], 4},
        {["lib/gone.ex", "A.z/0", "Old"], 1}
      ])

    new = [site("lib/a.ex", :new, 3)]
    files = ["test/support/old.ex"]
    assert %{new: [entry]} = judge(new, committed, uncompiled: files)
    assert %{ceiling: 3, assumed: 2, verdict: :holds} = entry

    new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :more, 3)]
    assert %{new: [entry, _]} = judge(new, committed, uncompiled: files)
    assert %{assumed: 2, verdict: {:rises, 4}} = entry
  end

  test "a file whose calls are not all recorded leaves it unknown whether a ceiling holds" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 0}, {["lib/b.ex", "A.x/0", "Old"], 1}])
    new = [site("lib/a.ex", :new, 3)]
    assert %{new: [entry]} = judge(new, committed, unsure: ["lib/c.ex"])
    assert entry.verdict == {:unknown, ["lib/c.ex"]}
    refute NewCalls.final?(entry)

    # What is recorded is enough for a rise.
    new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :more, 3)]
    assert %{new: [%{verdict: {:rises, 2}} | _]} = judge(new, committed, unsure: ["lib/c.ex"])
  end

  test "a tag's own row counts 0 whatever it says, so a baseline of alpha.1 hides no new call" do
    for tag_count <- [0, 1] do
      committed =
        baseline([
          {["lib/old.ex", "(tag)", "Old"], tag_count},
          {["lib/a.ex", "A.known/0", "Old"], 1}
        ])

      known = site("lib/a.ex", :known, 3)
      new = site("lib/a.ex", :new, 5)

      assert %{new: [%{ceiling: 1, verdict: {:rises, 2}}]} = judge([known, new], committed)
    end
  end

  test "a tag with only its row of 0 has the ceiling 0: its first call is a rise, not unset" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 0}])
    first = site("lib/a.ex", :run, 3)

    assert %{new: [%{ceiling: 0, verdict: {:rises, 1}}], known: [], unset: []} =
             judge([first], committed)
  end

  test "a tag with no row has no ceiling, so its calls are not new" do
    site = site("lib/a.ex", :run, 3)
    other = baseline([{["lib/other.ex", "(tag)", "Other"], 0}])

    for committed <- [:missing, baseline([]), other] do
      unused = fn _tags -> flunk("the project is only read for new calls") end

      assert NewCalls.judge([site], committed, unused) == %{new: [], known: [], unset: [site]}
    end
  end

  test "each callee is judged on its own" do
    committed =
      baseline([
        {["lib/old.ex", "(tag)", "Old"], 0},
        {["lib/a.ex", "A.run/0", "Old"], 1},
        {["lib/other.ex", "(tag)", "Other"], 0}
      ])

    # The call of Old became one of Other: Other rises although the rule's total does not.
    assert %{new: [%{tag: %{target: Other}, ceiling: 0, verdict: {:rises, 1}}]} =
             judge([site("lib/a.ex", :run, 3, Other)], committed)
  end

  test "new calls come in file and line order" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 0}])
    sites = [site("lib/a.ex", :z, 2), site("lib/a.ex", :b, 9), site("lib/b.ex", :a, 1)]

    assert %{new: new} = judge(sites, committed)
    assert Enum.map(new, &hd(&1.sites)) == sites
    assert Enum.all?(new, &(&1.verdict == {:rises, 3}))
  end

  test "a tag's key and its call sites' keys share the callee" do
    site = site("lib/a.ex", :run, 1, {Old, :go, 1})
    assert List.last(Join.site_key(site)) == List.last(Join.tag_key(site.callee_tag, "/"))
  end
end
