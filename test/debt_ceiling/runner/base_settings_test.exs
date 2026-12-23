defmodule DebtCeiling.Runner.BaseSettingsTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # A pull request that weakens `deadlines:`, `debt_tags:` or `strict:` is listed under `--base`, so the
  # reviewer sees it. It informs and never fails by itself.

  alias DebtCeiling.Test.{GitRepo, StubSource}

  @tags ~s([{Old, reason: "r", until: ~D[2027-06-30], on_due: :fail}, {{Old, :go, 1}, reason: "x"}])

  defp write(repo, top) do
    GitRepo.write(
      repo,
      ".debt_ceiling.exs",
      "[rules: [calls: [source: :debt_tags], other: [source: DebtCeiling.Test.StubSource]]" <>
        Enum.map_join(top, "", &", #{&1}") <> "]\n"
    )
  end

  # `main` has `base` at the top level, the branch `head`; returns the lifecycle of the check.
  defp lifecycle(repo, base, head) do
    write(repo, base)
    stub(repo, %{other: %{"lib/a.ex" => 1}})
    baseline(repo, :other, %{"lib/a.ex" => 1})
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    write(repo, head)
    GitRepo.commit(repo, "change the settings")

    report = run!(repo, mode: :check, base: "main")
    assert %{status: :pass} = outcome(report, :other)
    report.lifecycle
  end

  test "dropping deadlines: [on_due: :fail] lists the debt rules and names the key", %{repo: repo} do
    lifecycle = lifecycle(repo, ["deadlines: [on_due: :fail]"], [])

    assert lifecycle.changed_rules == [:calls]
    assert lifecycle.changed_settings == [:deadlines]
  end

  test "strict: and a tag's date are named too, and a removed tag", %{repo: repo} do
    lifecycle =
      lifecycle(repo, ["strict: true", "debt_tags: #{@tags}"], [
        "debt_tags: #{String.replace(@tags, "2027-06-30", "2099-06-30")}"
      ])

    assert lifecycle.changed_rules == [:calls]
    assert lifecycle.changed_settings == [:strict, :debt_tags]
  end

  test "a removed entry is a change", %{repo: repo} do
    lifecycle = lifecycle(repo, ["debt_tags: #{@tags}"], ["debt_tags: [{Old, reason: \"r\"}]"])
    assert lifecycle.changed_settings == [:debt_tags]
  end

  test "reordering keys or entries is no change", %{repo: repo} do
    reordered =
      ~s([{{Old, :go, 1}, reason: "x"}, {Old, on_due: :fail, until: ~D[2027-06-30], reason: "r"}])

    lifecycle =
      lifecycle(repo, ["debt_tags: #{@tags}", "deadlines: [on_due: :fail]"], [
        "deadlines: [on_due: :fail]",
        "debt_tags: #{reordered}"
      ])

    assert lifecycle.changed_rules == []
    assert lifecycle.changed_settings == []
  end

  test "settings that did not change list nothing", %{repo: repo} do
    lifecycle = lifecycle(repo, ["strict: true"], ["strict: true", "exclude: []"])
    assert %{changed_rules: [], changed_settings: []} = lifecycle
  end

  test "an advisory source's rule is unaffected: only rules on debt tags list", %{repo: repo} do
    assert StubSource
    lifecycle = lifecycle(repo, ["strict: true"], ["strict: false"])
    assert lifecycle.changed_rules == [:calls]
    refute :other in lifecycle.changed_rules
  end
end
