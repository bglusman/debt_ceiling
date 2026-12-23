defmodule DebtCeiling.CLITest do
  use ExUnit.Case, async: true

  alias DebtCeiling.CLI

  # A strict debt tag must not fail the compile before the run.
  @compile_task "compile --no-warnings-as-errors --debt-quiet"

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp write_config(dir, text), do: File.write!(Path.join(dir, ".debt_ceiling.exs"), text)

  # The Mix tasks it would run, in order, without running them.
  defp tasks(dir) do
    :ok = CLI.prepare_project(&send(self(), {:task, Enum.join([&1 | &2], " ")}), dir)
    collect([])
  end

  defp collect(acc) do
    receive do
      {:task, name} -> collect([name | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "prepare_project/2" do
    test "loads paths only when every rule uses a built-in source", %{tmp_dir: dir} do
      write_config(dir, """
      [
        rules: [
          a: [pattern: {:call, Application, :get_env}],
          b: [source: :regex, regex: "TODO"],
          c: [source: DebtCeiling.Sources.Pattern, pattern: {:module, Foo}],
          d: [source: DebtCeiling.Sources.Regex, regex: "x"],
          e: false
        ]
      ]
      """)

      assert tasks(dir) == ["loadpaths"]
    end

    test "compiles the project when a rule's source is a module of its own", %{tmp_dir: dir} do
      write_config(dir, """
      [rules: [a: [source: :regex, regex: "x"], mine: [source: MyApp.DebtSource]]]
      """)

      assert tasks(dir) == ["loadpaths", @compile_task]
    end

    test "leaves the compile for debt tags to their source", %{tmp_dir: dir} do
      for source <- [":debt_tags", "DebtCeiling.Sources.DebtTags"] do
        write_config(dir, "[rules: [debt_calls: [source: #{source}]]]")
        assert tasks(dir) == ["loadpaths"]
      end
    end

    test "a source it cannot read without running the config compiles too", %{tmp_dir: dir} do
      write_config(dir, """
      source = Module.concat([MyApp, Source])
      [rules: [mine: [source: source]]]
      """)

      assert tasks(dir) == ["loadpaths", @compile_task]
    end

    test "a source module the config resolves without writing it compiles", %{tmp_dir: dir} do
      write_config(dir, """
      {rules, _} = Code.eval_string("[mine: [source: MyApp.Source]]")
      [rules: rules]
      """)

      assert tasks(dir) == ["loadpaths", @compile_task]
    end

    test "built-in sources may be written with Elixir.", %{tmp_dir: dir} do
      write_config(dir, "[rules: [a: [source: Elixir.DebtCeiling.Sources.Regex, regex: \"x\"]]]")
      assert tasks(dir) == ["loadpaths"]
    end

    test "the config is parsed, not evaluated", %{tmp_dir: dir} do
      write_config(dir, "send(self(), :evaluated)\n[rules: [mine: [source: MyApp.Source]]]")
      assert tasks(dir) == ["loadpaths", @compile_task]
      refute_received :evaluated
    end

    test "a missing or broken config compiles nothing (the run reports it)", %{tmp_dir: dir} do
      assert tasks(dir) == ["loadpaths"]

      for text <- [
            "raise \"boom\"",
            ":not_a_list",
            "[rules: :nope]",
            "[rules: [a: 1, b: [1, 2]]]",
            "[rules: [a: [source: MyApp.Source]"
          ] do
        write_config(dir, text)
        assert tasks(dir) == ["loadpaths"], text
      end
    end
  end
end
