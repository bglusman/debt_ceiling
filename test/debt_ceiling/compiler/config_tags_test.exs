defmodule DebtCeiling.Compiler.ConfigTagsTest do
  # The app is this package itself.
  use ExUnit.Case, async: true

  alias DebtCeiling.Compiler.{App, ConfigTags}
  alias DebtCeiling.Tags

  defp missing(targets, skip \\ []) do
    {:ok, tags} = Tags.from_config(Enum.map(targets, &{&1, reason: "r"}))
    for tag <- ConfigTags.missing(App.current(), tags, skip), do: tag.target
  end

  test "finds functions and macros at every arity they are exported with" do
    there = [
      {DebtCeiling.Runner, :run, 1},
      {DebtCeiling.Runner, :run, 2},
      {Logger, :info, 1},
      {URI, :parse, 1},
      {:ets, :new, 2},
      DebtCeiling.Runner
    ]

    gone = [
      {DebtCeiling.Runner, :run, 3},
      # Private.
      {DebtCeiling.Runner, :judge, 3},
      {Logger, :info, 3},
      {URI, :pars, 1},
      {:ets, :new, 1}
    ]

    assert missing(there ++ gone) == gone
  end

  test "says nothing about a module it cannot read" do
    assert missing([{Not.Here, :f, 1}, {:erlang, :nope, 1}, Not.Here]) == []
  end

  test "finds the other arities of functions and macros in modules without docs" do
    other = fn targets, unread ->
      {:ok, tags} = Tags.from_config(Enum.map(targets, &{&1, reason: "r"}))
      ConfigTags.other_arities(App.current(), tags, unread)
    end

    jason = [{Jason, "jason"}]
    decode = {Jason, :decode, 1}

    assert other.([decode], jason) == [{decode, [{Jason, :decode, 2}], "jason"}]
    assert other.([decode, {Jason, :decode, 2}], jason) == []
    assert other.([{Jason, :decode, 7}], jason) == []
    assert other.([decode, Jason], jason) == []
    assert other.([decode], []) == []

    sigil = {Jason.Helpers, :json_map, 1}
    assert other.([sigil], [{Jason.Helpers, "jason"}]) == []
  end

  test "leaves out the apps it is told to" do
    assert missing([{Jason, :nope, 1}]) == [{Jason, :nope, 1}]
    assert missing([{Jason, :nope, 1}], ["jason"]) == []
  end
end
