defmodule Mix.Tasks.DebtCeilingOwnSourceTest do
  use ExUnit.Case, async: true

  # A source module of the project's own, named by a config that does not write `source:` itself
  # (it evaluates another file, or builds the rule), is compiled for on a fresh checkout, and a stale
  # one is compiled again.

  import DebtCeiling.Test.MixProject

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp project(dir, config, source_body) do
    write(dir, %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => config,
      "config/rules.exs" => ~S|[custom: [source: Shop.MySource, flag: true]]|,
      "lib/my_source.ex" => """
      defmodule Shop.MySource do
        @behaviour DebtCeiling.Source
        def id, do: :my_source
        def default_policy, do: :ceiling
        def option_keys, do: [:flag]
        def findings(_context, _opts), do: {:ok, #{source_body}}
      end
      """
    })
  end

  @eval_file """
  {rules, _} = Code.eval_file("config/rules.exs")
  [rules: rules]
  """

  @keyword_put """
  rules = Keyword.put([], :custom, source: Shop.MySource)
  [rules: rules]
  """

  for {name, config} <- [{"Code.eval_file", @eval_file}, {"Keyword.put", @keyword_put}] do
    test "a source named through #{name} works on a fresh checkout", %{tmp_dir: dir} do
      project(dir, unquote(config), "[]")
      assert {output, 0} = mix(dir, ["debt_ceiling"])
      refute output =~ "is not available"
      assert output =~ "custom"
    end
  end

  test "a stale source module is compiled again", %{tmp_dir: dir} do
    project(
      dir,
      @eval_file,
      ~S|[DebtCeiling.Finding.new(rule: :custom, kind: :k, file: "lib/a.ex", message: "m")]|
    )

    assert {_, 0} = mix(dir, ["debt_ceiling.update"])
    assert {_, 0} = mix(dir, ["debt_ceiling", "--check"])

    # Changed after the last compile: the run must count with the new code.
    project(dir, @eval_file, "[]")
    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"])
    assert output =~ "custom"
  end
end
