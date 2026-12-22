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

  defp judge(sites, committed),
    do: NewCalls.judge(sites, committed, &NewCalls.totals(&1, sites, committed, []))

  test "a call without a row is new; a call its row covers is known" do
    known = site("lib/a.ex", :known, 3)
    new = site("lib/a.ex", :new, 5)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.known/0", "Old"], 1}])

    assert %{new: [entry], known: [^known], unset: []} = judge([known, new], committed)
    assert entry == %{tag: new.callee_tag, sites: [new], ceiling: 2, total: 3}
    assert NewCalls.rise?(entry)
  end

  test "one more call than the row has is new" do
    sites = for line <- [3, 4, 5], do: site("lib/a.ex", :run, line)

    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.run/0", "Old"], 2}])

    assert %{new: [%{sites: [%{line: 5}], ceiling: 3, total: 4}], known: [_, _]} =
             judge(sites, committed)
  end

  test "a moved call is new at its place but does not raise the ceiling" do
    committed =
      baseline([{["lib/old.ex", "(tag)", "Old"], 1}, {["lib/a.ex", "A.before/0", "Old"], 1}])

    assert %{new: [entry]} = judge([site("lib/a.ex", :renamed, 3)], committed)
    refute NewCalls.rise?(entry)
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
    assert %{new: [%{tag: %{target: Other}, ceiling: 1, total: 2} = entry]} =
             judge([site("lib/a.ex", :run, 3, Other)], committed)

    assert NewCalls.rise?(entry)
  end

  test "new calls come in file and line order" do
    committed = baseline([{["lib/old.ex", "(tag)", "Old"], 1}])
    sites = [site("lib/a.ex", :z, 2), site("lib/a.ex", :b, 9), site("lib/b.ex", :a, 1)]

    assert %{new: new} = judge(sites, committed)
    assert Enum.map(new, &hd(&1.sites)) == sites
    assert Enum.map(new, & &1.total) == [4, 4, 4]
  end

  test "totals/4 takes the committed rows of files not compiled yet" do
    committed =
      baseline([
        {["apps/b/lib/old.ex", "(tag)", "Old"], 1},
        {["apps/a/lib/a.ex", "A.run/0", "Old"], 3},
        {["apps/b/lib/b.ex", "B.run/0", "Old"], 5}
      ])

    sites = [site("apps/b/lib/b.ex", :run, 1)]
    unrecorded = ["apps/a/lib/a.ex", "apps/b/lib/old.ex"]

    assert NewCalls.totals(["Old"], sites, committed, unrecorded) == %{"Old" => 1 + 1 + 3}
    assert NewCalls.totals(["Old"], sites, committed, []) == %{"Old" => 2}
    assert NewCalls.totals(["Unknown"], sites, committed, []) == %{"Unknown" => 1}
  end

  test "a tag's key and its call sites' keys share the callee" do
    site = site("lib/a.ex", :run, 1, {Old, :go, 1})
    assert List.last(Join.site_key(site)) == List.last(Join.tag_key(site.callee_tag, "/"))
  end
end
