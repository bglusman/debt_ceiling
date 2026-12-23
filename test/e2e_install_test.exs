defmodule DebtCeiling.E2EInstallTest do
  # The docs' setup, copied from them as they stand, in a project that has the package as a dependency.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.ManyFiles

  setup {DebtCeiling.Test.TmpDir, :unique}

  @moduletag :e2e
  # Several runs of Mix, a release among them, beside the rest of the suite.
  @moduletag timeout: 300_000

  @root Path.expand("..", __DIR__)

  # The guides' functions of `mix.exs` (the dependency from the configuration guide, the rest from the
  # debt tags guide), with the dependency's version replaced by a path to this package,
  # and "# ..." by what a project has there. `def cli`, which the debt tags guide has for who counts in `:test`, is
  # there on request.
  defp readme_mix_exs(cli? \\ false) do
    configuration = File.read!(Path.join(@root, "guides/configuration.md"))
    debt_tags = File.read!(Path.join(@root, "guides/debt-tags.md"))

    [deps] =
      Regex.run(~r/```elixir\n(def deps do\n.*?)```/s, configuration, capture: :all_but_first)

    [project] =
      Regex.run(~r/```elixir\n(def project do\n.*?)```/s, debt_tags, capture: :all_but_first)

    [cli] = Regex.run(~r/```elixir\n(def cli do\n.*?)```/s, debt_tags, capture: :all_but_first)

    [version] = Regex.run(~r/"~> [^"]+"/, deps)
    deps = replace(deps, version, "path: #{inspect(@root)}")

    project =
      replace(project, "# ...\n", ~s(app: :shop, version: "0.1.0", deps: deps\(\),\n))

    "defmodule Shop.MixProject do\n  use Mix.Project\n\n#{project}\n#{deps}\n#{if cli?, do: cli}end\n"
  end

  defp replace(text, old, new) do
    assert text =~ old
    String.replace(text, old, new, global: false)
  end

  defp files(dir), do: Path.wildcard(Path.join(dir, "**"), match_dot: true)

  test "works in dev and test, and leaves nothing in production", %{tmp_dir: dir} do
    write(dir, %{
      "mix.exs" => readme_mix_exs(),
      ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]",
      "lib/pricing.ex" => """
      defmodule Shop.Pricing do
        @doc debt: [reason: "pricing v1"]
        def compute(a), do: a
      end
      """,
      "lib/orders.ex" => """
      defmodule Shop.Orders do
        def total(a), do: Shop.Pricing.compute(a)
      end
      """
    })

    assert {output, 0} = mix_alone(dir, ["compile"])

    assert output =~
             "debt: Shop.Pricing.compute/1 is tagged as debt (pricing v1) and has no ceiling yet"

    assert {output, 0} = mix_alone(dir, ["debt_ceiling"])
    assert output =~ "Updated .debt_ceiling/debt_calls.txt (none -> 1)"
    refute File.exists?(Path.join(dir, "_build/test"))

    # In the environment of the guide's `def cli`.
    write(dir, %{"mix.exs" => readme_mix_exs(true)})
    assert {output, 0} = mix_alone(dir, ["debt_ceiling", "--check"])
    assert output =~ "ok debt_calls: 1 (baseline 1)"
    assert File.dir?(Path.join(dir, "_build/test/debt_ceiling"))

    assert {output, 0} = mix_alone(dir, ["compile", "--warnings-as-errors"], "prod")
    refute output =~ "debt"
    assert {_output, 0} = mix_alone(dir, ["release"], "prod")

    built = files(Path.join(dir, "_build/prod"))

    assert Enum.any?(
             built,
             &String.ends_with?(&1, "rel/shop/lib/shop-0.1.0/ebin/Elixir.Shop.Orders.beam")
           )

    assert Enum.filter(built, &(Path.relative_to(&1, dir) =~ "debt_ceiling")) == []

    # A release has thousands of files, and `File` reads them all through one process, shared with the
    # tests that run at the same time.
    for file <- built do
      case ManyFiles.read(file) do
        {:ok, content} -> refute content =~ "DebtCeiling", file
        {:error, reason} -> assert reason == :eisdir, file
      end
    end
  end
end
