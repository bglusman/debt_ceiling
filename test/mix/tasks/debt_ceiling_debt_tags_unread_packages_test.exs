defmodule Mix.Tasks.DebtCeiling.DebtTagsUnreadPackagesTest do
  # A `:debt_tags` rule on calls of packages that are compiled without docs.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.{Baseline, Calls}

  setup {DebtCeiling.Test.TmpDir, :unique}

  @tag_old ~s(@doc debt: [reason: "v1"])

  defp package(name, options) do
    """
    defmodule #{Macro.camelize(name)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "0.1.0", elixirc_options: [#{options}]]
    end
    """
  end

  defp depx(tag) do
    """
    defmodule Depx do
      #{tag}
      def old(x, y \\\\ 1), do: x * y
      def new(x), do: x
    end
    """
  end

  # A shop with that many calls of `Depx.old/2` and `Depx.old/1`.
  defp calls(two, one) do
    calls = List.duplicate("Depx.old(x, 2)", two) ++ List.duplicate("Depx.old(x)", one)
    %{"lib/shop.ex" => "defmodule Shop do\n  def all(x), do: [#{Enum.join(calls, ", ")}]\nend\n"}
  end

  defp config(targets \\ []) do
    tags = Enum.map_join(targets, ", ", &"{#{&1}, reason: \"v1\"}")
    %{".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]], debt_tags: [#{tags}]]"}
  end

  defp debt(dir, args \\ []) do
    {output, status} = mix(dir, ["debt_ceiling" | args])
    {status, output}
  end

  defp totals(dir) do
    {:ok, %Baseline{rows: rows}} = Baseline.read(dir, :debt_calls)

    rows
    |> Enum.group_by(fn {[_, _, callee], _} -> callee end, &elem(&1, 1))
    |> Map.new(fn {callee, counts} -> {callee, Enum.sum(counts)} end)
  end

  defp shop(dir, files) do
    deps = ~s(, deps: [{:depx, path: "vendor/depx"}])
    write(dir, Map.merge(%{"mix.exs" => mix_exs(:shop, deps)}, files))
  end

  test "tags of its functions at one arity do not hide the calls at another", %{tmp_dir: dir} do
    shop(dir, %{
      "vendor/depx/mix.exs" => package("depx", ""),
      "vendor/depx/lib/depx.ex" => depx(@tag_old)
    })

    write(dir, Map.merge(config(), calls(8, 1)))
    assert {0, _} = debt(dir)
    before = %{"Depx.old/2" => 10}
    assert totals(dir) == before

    write(dir, %{
      "vendor/depx/mix.exs" => package("depx", "docs: false"),
      "vendor/depx/lib/depx.ex" => depx("")
    })

    assert {1, output} = debt(dir)

    assert output =~
             "docs are missing for Depx in depx; debt tags cannot be read, and the baseline has some " <>
               "of depx's. With docs: false in its own mix.exs"

    assert output =~ "at each arity"

    write(dir, config(["{Depx, :old, 2}"]))

    for args <- [[], ["--check"]] do
      assert {1, output} = debt(dir, args)

      assert output =~
               "error: debt_tags: 1 call of Depx.old/1 is not counted, and Depx.old/2 would fall " <>
                 "from 10 to 9."

      assert output =~ "tag Depx.old/1 in debt_tags: too"
      assert totals(dir) == before
    end

    write(dir, config(["{Depx, :old, 1}", "{Depx, :old, 2}"]))
    assert {0, output} = debt(dir)
    refute output =~ "without docs"
    assert totals(dir) == %{"Depx.old/2" => 9, "Depx.old/1" => 2}

    write(dir, calls(8, 2))
    assert {1, output} = debt(dir, ["--check"])
    assert output =~ "rose Depx.old/1: 3"
  end

  test "a tag at one arity is reported, and counts while nothing falls", %{tmp_dir: dir} do
    shop(dir, %{
      "vendor/depx/mix.exs" => package("depx", "docs: false"),
      "vendor/depx/lib/depx.ex" => depx("")
    })

    write(dir, Map.merge(config(["{Depx, :old, 2}"]), calls(2, 1)))

    note =
      "note: debt_tags: Depx.old/2 is tagged, but its module also has Depx.old/1, and without docs in " <>
        "depx it is not known whether they are one function. Calls of Depx.old/1 are not counted: tag " <>
        "it too if they should be."

    assert {0, output} = debt(dir)
    assert output =~ note
    assert totals(dir) == %{"Depx.old/2" => 3}

    write(dir, calls(1, 1))
    assert {1, output} = debt(dir)
    assert output =~ "Depx.old/2 would fall from 3 to 2."
    assert totals(dir) == %{"Depx.old/2" => 3}

    # No call at the other arity is left that could be one of them.
    write(dir, calls(1, 0))
    assert {0, output} = debt(dir)
    assert output =~ note
    assert totals(dir) == %{"Depx.old/2" => 2}
  end

  # Such a file calls no tagged code, so nothing else needs its calls.
  test "calls at another arity are seen in a file that has no others", %{tmp_dir: dir} do
    shop(dir, %{
      "vendor/depx/mix.exs" => package("depx", ""),
      "vendor/depx/lib/depx.ex" => depx(@tag_old),
      "lib/other.ex" => "defmodule Other do\n  def f(x), do: Depx.old(x)\nend\n"
    })

    write(dir, Map.merge(config(), calls(2, 0)))
    assert {0, _} = debt(dir)
    assert totals(dir) == %{"Depx.old/2" => 4}

    write(dir, %{"vendor/depx/mix.exs" => package("depx", "docs: false")})
    write(dir, config(["{Depx, :old, 2}"]))
    error = "1 call of Depx.old/1 is not counted, and Depx.old/2 would fall from 4 to 3."
    assert {1, output} = debt(dir)
    assert output =~ error

    # Also when its calls cannot be read: what it calls can.
    path = Calls.record_path(Path.join(dir, "_build/dev/debt_ceiling/calls"), "lib/other.ex")
    {tag, format, version, outline} = path |> File.read!() |> :erlang.binary_to_term()
    broken = {tag, format, version, %{outline | calls: "corrupt"}}
    File.write!(path, :erlang.term_to_binary(broken))
    assert {1, output} = debt(dir)
    assert output =~ error
    assert totals(dir) == %{"Depx.old/2" => 4}
  end

  test "a tag of its whole module is enough", %{tmp_dir: dir} do
    shop(dir, %{
      "vendor/depx/mix.exs" => package("depx", ""),
      "vendor/depx/lib/depx.ex" => depx(@tag_old)
    })

    write(dir, Map.merge(config(), calls(1, 1)))
    assert {0, _} = debt(dir)
    write(dir, %{"vendor/depx/mix.exs" => package("depx", "docs: false")})
    write(dir, config(["Depx"]))
    assert {0, output} = debt(dir)
    refute output =~ "without docs"
    assert totals(dir) == %{"Depx" => 3}
  end

  test "is noted once in a report, when its code is called", %{tmp_dir: dir} do
    deps =
      for name <- ["depx", "depy", "depz"],
          do: ~s({:#{name}, path: "vendor/#{name}"})

    write(dir, %{
      "mix.exs" => mix_exs(:shop, ", deps: [#{Enum.join(deps, ", ")}]"),
      ".debt_ceiling.exs" => """
      [rules: [debt_calls: [source: :debt_tags], more: [source: :debt_tags, tier: :advisory]]]
      """,
      "vendor/depx/mix.exs" => package("depx", "docs: false"),
      "vendor/depx/lib/depx.ex" => depx(""),
      "vendor/depx/lib/other.ex" => "defmodule Depx.Other do\n  def f(x), do: x\nend\n",
      # Not called.
      "vendor/depy/mix.exs" => package("depy", "docs: false"),
      "vendor/depy/lib/depy.ex" => "defmodule Depy do\n  def f(x), do: x\nend\n",
      # An Erlang module may have no docs whatever the options.
      "vendor/depz/mix.exs" => package("depz", ""),
      "vendor/depz/src/depz.erl" => "-module(depz).\n-export([f/1]).\nf(X) -> X.\n",
      "lib/shop.ex" => """
      defmodule Shop do
        def all(x), do: [Depx.old(x), Depx.new(x), Depx.Other.f(x), :depz.f(x)]
      end
      """
    })

    assert {0, output} = debt(dir)

    assert ["note: depx was compiled without docs; debt tags in it cannot be read"] =
             Regex.run(~r/note: .*without docs.*/, output)

    assert length(String.split(output, "without docs")) == 2
  end

  test "is not noted when each call has a tag of the config", %{tmp_dir: dir} do
    shop(dir, %{
      "vendor/depx/mix.exs" => package("depx", "docs: false"),
      "vendor/depx/lib/depx.ex" => depx("")
    })

    write(dir, Map.merge(config(["{Depx, :old, 1}", "{Depx, :old, 2}"]), calls(1, 1)))
    assert {0, output} = debt(dir)
    refute output =~ "without docs"
  end

  test "is noted beside deadlines, which count for the project's own tags only", %{tmp_dir: dir} do
    due = "@doc debt: [reason: \"v1\", until: ~D[2020-01-31], on_due: :fail]"
    deps = for name <- ["depx", "depy"], do: ~s({:#{name}, path: "vendor/#{name}"})

    shop = fn tag ->
      """
      defmodule Shop.Own do
        #{tag}
        def old(x), do: x
      end

      defmodule Shop do
        def all(x), do: [Shop.Own.old(x), Depx.old(x, 2), Depy.f(x)]
      end
      """
    end

    write(dir, %{
      "mix.exs" => mix_exs(:shop, ", deps: [#{Enum.join(deps, ", ")}]"),
      "vendor/depx/mix.exs" => package("depx", ""),
      "vendor/depx/lib/depx.ex" => depx(due),
      "vendor/depy/mix.exs" => package("depy", "docs: false"),
      "vendor/depy/lib/depy.ex" => "defmodule Depy do\n  def f(x), do: x\nend\n",
      "lib/shop.ex" => shop.("")
    })

    write(dir, config())
    note = "note: depy was compiled without docs"

    assert {0, output} = debt(dir)
    assert output =~ note
    refute output =~ "Overdue"
    refute output =~ "note: Depx"
    assert totals(dir) == %{"Depx.old/2" => 2}

    write(dir, %{"lib/shop.ex" => shop.(due)})
    assert {1, output} = debt(dir)
    assert output =~ note
    assert output =~ "Overdue debt\n  Shop.Own.old/1 was due 2020-01-31"
    refute output =~ "Depx.old/2 was due"
  end
end
