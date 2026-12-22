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
    more = Map.merge(%{changed: [], unrecorded: [], unsure: []}, Map.new(more))

    NewCalls.judge(sites, committed, fn callees ->
      NewCalls.totals(callees, sites, committed, more)
    end)
  end

  test "a call without a row is new; a call its row covers is known" do
    known = site("lib/a.ex", :known, 3)
    new = site("lib/a.ex", :new, 5)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.known/0", "Old"], 1}])

    assert %{new: [entry], known: [^known], unset: []} = judge([known, new], committed)
    assert entry == %{tag: new.callee_tag, sites: [new], ceiling: 2, verdict: {:rises, 3}}
  end

  test "one more call than the row has is new" do
    sites = for line <- [3, 4, 5], do: site("lib/a.ex", :run, line)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.run/0", "Old"], 2}])

    assert %{new: [%{sites: [%{line: 5}], ceiling: 3, verdict: {:rises, 4}}], known: [_, _]} =
             judge(sites, committed)
  end

  test "a moved call is new at its place but does not raise the ceiling" do
    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.before/0", "Old"], 1}])

    assert %{new: [%{verdict: :holds}]} = judge([site("lib/a.ex", :renamed, 3)], committed)
  end

  describe "with files that are about to be compiled again" do
    @committed [{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/b.ex", "A.run/0", "Old"], 1}]

    defp verdict(sites, more) do
      assert %{new: [%{verdict: verdict}]} = judge(sites, baseline(@committed), more)
      verdict
    end

    test "a rise that depends on their old calls is undecided" do
      changed = [site("lib/b.ex", :run, 1), site("lib/b.ex", :run, 2), site("lib/c.ex", :x, 1)]
      new = [site("lib/a.ex", :new, 3)]

      assert verdict(new, changed: changed) == {:undecided, ["lib/b.ex", "lib/c.ex"]}
      # Those of another callee do not matter.
      assert verdict(new, changed: [site("lib/b.ex", :run, 1, Other)]) == :holds
    end

    test "a rise without them is a rise, by at least that much" do
      new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :new, 4)]
      assert verdict(new, changed: [site("lib/b.ex", :run, 1)]) == {:rises_at_least, 3}
    end
  end

  test "a file whose calls are not all recorded leaves it unknown whether a ceiling holds" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/b.ex", "A.x/0", "Old"], 1}])
    new = [site("lib/a.ex", :new, 3)]
    assert %{new: [%{verdict: verdict}]} = judge(new, committed, unsure: ["lib/c.ex"])
    assert verdict == {:unknown, ["lib/c.ex"]}

    # What is recorded is enough for a rise.
    new = [site("lib/a.ex", :new, 3), site("lib/a.ex", :more, 3)]
    assert %{new: [%{verdict: {:rises, 3}} | _]} = judge(new, committed, unsure: ["lib/c.ex"])
  end

  test "a tag with no row has no ceiling, so its calls are not new" do
    site = site("lib/a.ex", :run, 3)
    other = baseline([{["lib/other.ex", "(tag)", "Other"], 1}])

    for committed <- [:missing, baseline([]), other] do
      no_totals = fn _callees -> flunk("totals are only needed for new calls") end

      assert NewCalls.judge([site], committed, no_totals) == %{new: [], known: [], unset: [site]}
    end
  end

  test "each callee is judged on its own" do
    committed =
      baseline([
        {["lib/old.ex", "(tag)", "Old"], 1},
        {["lib/a.ex", "A.run/0", "Old"], 1},
        {["lib/other.ex", "(tag)", "Other"], 1}
      ])

    # The call of Old became one of Other: Other rises although the rule's total does not.
    assert %{new: [%{tag: %{target: Other}, ceiling: 1, verdict: {:rises, 2}}]} =
             judge([site("lib/a.ex", :run, 3, Other)], committed)
  end

  test "new calls come in file and line order" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 1}])
    sites = [site("lib/a.ex", :z, 2), site("lib/a.ex", :b, 9), site("lib/b.ex", :a, 1)]

    assert %{new: new} = judge(sites, committed)
    assert Enum.map(new, &hd(&1.sites)) == sites
    assert Enum.all?(new, &(&1.verdict == {:rises, 4}))
  end

  test "totals/4 takes the committed rows of files not compiled yet" do
    committed =
      baseline([
        {["apps/b/lib/old.ex", "(tag)", "Old"], 1},
        {["apps/a/lib/a.ex", "A.run/0", "Old"], 3},
        {["apps/b/lib/b.ex", "B.run/0", "Old"], 5}
      ])

    sites = [site("apps/b/lib/b.ex", :run, 1)]
    none = %{changed: [], unrecorded: [], unsure: []}
    unrecorded = ["apps/a/lib/a.ex", "apps/b/lib/old.ex"]
    total = fn callee, more -> NewCalls.totals([callee], sites, committed, more)[callee].least end

    assert total.("Old", %{none | unrecorded: unrecorded}) == 1 + 1 + 3
    assert total.("Old", none) == 2
    assert total.("Unknown", none) == 1
  end

  test "a tag's key and its call sites' keys share the callee" do
    site = site("lib/a.ex", :run, 1, {Old, :go, 1})
    assert List.last(Join.site_key(site)) == List.last(Join.tag_key(site.callee_tag, "/"))
  end
end
