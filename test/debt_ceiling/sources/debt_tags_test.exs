defmodule DebtCeiling.Sources.DebtTagsTest do
  # The options and what needs no compiled project. test/mix/tasks/debt_ceiling_debt_tags_test.exs runs
  # the source on real compiles.
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Join, Runner}
  alias DebtCeiling.Sources.DebtTags

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp rule(opts) do
    with {:ok, %{rules: [rule]}} <-
           Config.from_keyword([rules: [debt_calls: [source: :debt_tags] ++ opts]], "/x"),
         do: {:ok, rule}
  end

  test "a rule is a hard ceiling for each callee" do
    assert {:ok, rule} = rule([])
    assert %{source: DebtTags, policy: :ceiling, tier: :hard} = rule
    assert rule.opts[:group_by] == Join.group_column()
    assert {:ok, %{tier: :reviewed}} = rule(tier: :reviewed, message: "Ask first.")
    assert {:ok, _rule} = rule(group_by: Join.group_column())
    assert DebtTags.id() == :debt_tags
    assert DebtTags.needs() == :compiled
  end

  test "another policy, grouping or option is a config error" do
    for policy <- [:ledger, :signal] do
      assert rule(policy: policy) ==
               {:error,
                "rule :debt_calls: DebtCeiling.Sources.DebtTags supports only policy :ceiling, " <>
                  "got: #{inspect(policy)}"}
    end

    assert rule(group_by: 0) ==
             {:error,
              "rule :debt_calls: group_by is always 2 (the tagged callee) for debt tags, got: 0"}

    assert rule(count_macro_generated: "no") ==
             {:error, "rule :debt_calls: count_macro_generated must be a boolean, got: \"no\""}

    assert rule(message: "") ==
             {:error, "rule :debt_calls: message must be a non-empty string, got: \"\""}

    assert {:error, "unknown key :glob in rule :debt_calls; known keys: " <> known} =
             rule(glob: "*")

    assert known =~ ":count_macro_generated"
  end

  test "only files Mix compiles are read" do
    assert DebtTags.file_glob([]) == "**/*.ex"
  end

  test "explains what it counts" do
    assert DebtTags.explain([]) =~ "Calls that a macro generates count."
    assert DebtTags.explain(count_macro_generated: false) =~ "Calls that a macro generates do not"

    assert DebtTags.explain([]) =~
             "A tag of the project with until: is overdue from the day after that date (UTC)"

    assert DebtTags.explain([]) =~ "on_due: :fail"
  end

  test "a root other than the Mix project's is an error, not a count of zero", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.from_keyword([rules: [debt_calls: [source: :debt_tags]]], dir)

    assert {:ok, %{outcomes: [outcome]}} = Runner.run(dir, config: config, mode: :check)
    assert outcome.status == :fail

    assert outcome.error ==
             "debt tags are counted for the Mix project at #{File.cwd!()}, not for #{dir}: run " <>
               "this in the project's root (the umbrella's in an umbrella)"
  end

  test "bad options given directly are an error" do
    context = %Context{root: "/x", config: nil, rule: nil, cache_dir: "/x", today: ~D[2026-01-01]}
    assert {:error, "group_by is always 2" <> _} = DebtTags.findings(context, group_by: 7)
  end
end
