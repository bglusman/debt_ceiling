defmodule DebtCeiling.ReadmeTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Runner}

  @readme Path.expand("../README.md", __DIR__)

  # Every ```elixir block of the README that is a whole `.debt_ceiling.exs` (it starts with `[`).
  defp config_examples do
    ~r/```elixir\n(\[.*?)```/s
    |> Regex.scan(File.read!(@readme), capture: :all_but_first)
    |> List.flatten()
  end

  test "the README opens with the pointer to the Ruby gem" do
    assert @readme |> File.read!() |> String.split("\n") |> hd() ==
             "Looking for the Ruby gem? See the " <>
               "[master branch](https://github.com/bglusman/debt_ceiling/tree/master)."
  end

  test "every .debt_ceiling.exs example in the README loads" do
    %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})
    examples = config_examples()
    assert length(examples) >= 3

    for text <- examples do
      assert {:ok, keyword} = Config.eval_string(text, ".debt_ceiling.exs")
      assert {:ok, %Config{}} = Config.from_keyword(keyword, dir), text
    end
  end

  test "the section the no-config message points to exists" do
    assert Runner.no_config_message() =~ "see the README"
    assert File.read!(@readme) =~ "\n## Configuration: `.debt_ceiling.exs`\n"
  end
end
