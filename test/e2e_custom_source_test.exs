defmodule DebtCeiling.E2ECustomSourceTest do
  # The sources of the custom sources guide, copied from it as they stand: a source in a project's
  # `lib/` runs, and a production build with warnings as errors still passes without the package.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  setup {DebtCeiling.Test.TmpDir, :unique}

  @moduletag :e2e
  @moduletag timeout: 300_000

  @guide Path.expand("../guides/custom-sources.md", __DIR__)

  # The ```elixir block of the guide that defines `module`.
  defp guide_source(module) do
    ~r/```elixir\n((?:(?!```).)*defmodule #{Regex.escape(module)} do.*?)```/s
    |> Regex.run(File.read!(@guide), capture: :all_but_first)
    |> hd()
  end

  defp long_lines_files(dir, long?) do
    write(dir, %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => "[rules: [long_lines: [source: MyApp.Debt.LongLines, max: 110]]]",
      "lib/long_lines.ex" => guide_source("MyApp.Debt.LongLines"),
      "lib/shop.ex" => """
      defmodule Shop do
        def a, do: :short
        #{if long?, do: "# " <> String.duplicate("x", 130)}
      end
      """
    })
  end

  test "a long lines source runs from lib/, and counts a new long line as a rise", %{tmp_dir: dir} do
    long_lines_files(dir, false)

    assert {output, 0} = mix(dir, ["debt_ceiling"])
    assert output =~ "Updated .debt_ceiling/long_lines.txt (none -> 0)"

    long_lines_files(dir, true)
    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"])
    assert output =~ "FAIL long_lines: 1 (baseline 0)"
    assert output =~ "lib/shop.ex"
  end

  test "a production build with warnings as errors passes without the package", %{tmp_dir: dir} do
    write(dir, %{
      "mix.exs" => """
      defmodule Shop.MixProject do
        use Mix.Project

        def project, do: [app: :shop, version: "0.1.0"]
      end
      """,
      "lib/long_lines.ex" => guide_source("MyApp.Debt.LongLines"),
      "lib/big_files.ex" => guide_source("MyApp.Debt.BigFiles")
    })

    assert {output, 0} = mix_alone(dir, ["compile", "--warnings-as-errors"], "prod")
    refute output =~ "warning"
  end

  # The signal example uses the `violation:` field of `DebtCeiling.Finding`. It runs once that field is
  # there, and until then it is skipped, not passed.
  @violation_field? Map.has_key?(struct(DebtCeiling.Finding, []), :violation)

  @tag skip: if(@violation_field?, do: false, else: "Finding has no violation field yet")
  test "a signal source with the violation field fails the rule", %{tmp_dir: dir} do
    write(dir, %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" =>
        "[rules: [big_files: [source: MyApp.Debt.BigFiles, max_lines: 2, tier: :hard]]]",
      "lib/big_files.ex" => guide_source("MyApp.Debt.BigFiles"),
      "lib/shop.ex" => "defmodule Shop do\n  def a, do: 1\n  def b, do: 2\n  def c, do: 3\nend\n"
    })

    assert {output, 1} = mix(dir, ["debt_ceiling"])
    assert output =~ "FAIL big_files"
    assert output =~ "lib/shop.ex"
  end
end
