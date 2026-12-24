defmodule DebtCeiling.E2ESidecarTest do
  # The "A Mix project of its own" section of the custom sources guide, copied from it as it stands: the
  # sources live in `bin/debt_ceiling/`, and the tasks run from the repository root with `MIX_EXS`.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Test.GitRepo

  @moduletag :e2e
  @moduletag timeout: 300_000

  @guide Path.expand("../guides/custom-sources.md", __DIR__)
  @mix_exs [{"MIX_EXS", "bin/debt_ceiling/mix.exs"}]

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    %{repo: repo}
  end

  defp guide_source(module) do
    ~r/```elixir\n((?:(?!```).)*defmodule #{Regex.escape(module)} do.*?)```/s
    |> Regex.run(File.read!(@guide), capture: :all_but_first)
    |> hd()
  end

  # The guide's `mix.exs`, with the package taken from the test's code path instead of Hex.
  defp sidecar_mix_exs do
    String.replace(
      guide_source("DebtTools.MixProject"),
      ~s|deps: [{:debt_ceiling, "~> 0.1.0-alpha.2"}]|,
      "prune_code_paths: false, deps: []"
    )
  end

  defp project(repo, config, long?) do
    write(repo, %{
      "mix.exs" =>
        "defmodule Shop.MixProject do\n  use Mix.Project\n  def project, do: [app: :shop, version: \"0.1.0\"]\nend\n",
      ".gitignore" => "/_build/\n/bin/debt_ceiling/_build/\n/bin/debt_ceiling/deps/\n",
      ".debt_ceiling.exs" => config,
      "bin/debt_ceiling/mix.exs" => sidecar_mix_exs(),
      "bin/debt_ceiling/lib/long_lines.ex" => guide_source("MyApp.Debt.LongLines"),
      "lib/shop.ex" => """
      defmodule Shop do
        def a, do: :short
        #{if long?, do: "# " <> String.duplicate("x", 130)}
      end
      """
    })
  end

  @config "[rules: [long_lines: [source: MyApp.Debt.LongLines, max: 110]]]"

  test "the sources run from bin/debt_ceiling, and nothing of them lands in the app", %{
    repo: repo
  } do
    project(repo, @config, false)
    GitRepo.commit(repo, "main")

    assert {output, 0} = mix(repo, ["debt_ceiling"], nil, @mix_exs)
    assert output =~ "Updated .debt_ceiling/long_lines.txt (none -> 0)"

    # The baseline is at the repository root; the build is the sidecar's, and the app's is untouched.
    assert File.regular?(Path.join(repo, ".debt_ceiling/long_lines.txt"))
    assert File.dir?(Path.join(repo, "bin/debt_ceiling/_build"))
    refute File.exists?(Path.join(repo, "_build/dev"))
    refute File.exists?(Path.join(repo, "mix.lock"))

    GitRepo.commit(repo, "baseline")
    GitRepo.branch(repo, "feature")
    project(repo, @config, true)

    assert {output, 1} = mix(repo, ["debt_ceiling", "--check"], nil, @mix_exs)
    assert output =~ "FAIL long_lines: 1 (baseline 0)"

    assert {output, 1} = mix(repo, ["debt_ceiling", "--check", "--base", "main"], nil, @mix_exs)
    assert output =~ "FAIL long_lines: 1 (baseline 0, base 0)"
  end

  test "a debt tags rule says that the sidecar does not compile the app", %{repo: repo} do
    project(repo, "[rules: [old_api: [source: :debt_tags]]]", false)

    assert {output, 1} = mix(repo, ["debt_ceiling", "--check"], nil, @mix_exs)
    assert output =~ "FAIL old_api: error"
    assert output =~ "not compiled in this environment"

    assert output =~
             "MIX_EXS=bin/debt_ceiling/mix.exs makes this run compile that project, not the app"
  end
end
