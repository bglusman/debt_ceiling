defmodule DebtCeiling.SourceTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}

  setup {DebtCeiling.Test.TmpDir, :unique}

  # The example in the moduledoc is a source written from the docs: it must compile as printed (with warnings
  # as errors, as a production build may have them) and count what it says.
  test "the example in the moduledoc compiles without warnings and finds long lines", %{
    tmp_dir: dir
  } do
    {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} = Code.fetch_docs(DebtCeiling.Source)

    [_, example] =
      Regex.run(
        ~r/# lib\/my_app\/debt\/long_lines\.ex\n(.*?)\n\s*# \.debt_ceiling\.exs/s,
        moduledoc
      )

    code =
      example |> String.split("\n") |> Enum.map_join("\n", &String.replace_prefix(&1, "    ", ""))

    {modules, warnings} =
      Code.with_diagnostics(fn -> Code.compile_string(code) end) |> then(fn {m, d} -> {m, d} end)

    assert warnings == []
    assert [{source, _}] = modules
    assert source == Module.concat(MyApp.Debt, LongLines)

    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "short\nthis line is longer than ten\n")
    {:ok, config} = Config.from_keyword([], dir)
    rule = Rule.new(name: :long, source: source, policy: :ceiling, tier: :hard)

    ctx = %Context{
      root: dir,
      config: config,
      rule: rule,
      cache_dir: dir,
      today: ~D[2027-01-01],
      files: ["lib/a.ex"]
    }

    assert {:ok, [finding]} = source.findings(ctx, max: 10)
    assert {finding.file, finding.line, finding.message} == {"lib/a.ex", 2, "line longer than 10"}
  after
    :code.purge(MyApp.Debt.LongLines)
    :code.delete(MyApp.Debt.LongLines)
  end

  test "every callback has its own doc" do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(DebtCeiling.Source)

    callbacks = for {{:callback, name, _}, _, _, doc, _} <- docs, do: {name, doc}
    assert length(callbacks) == 10
    assert for({name, doc} <- callbacks, not is_map(doc) or doc == %{}, do: name) == []
  end
end
