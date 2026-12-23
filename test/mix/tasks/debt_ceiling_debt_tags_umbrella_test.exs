defmodule Mix.Tasks.DebtCeiling.DebtTagsUmbrellaTest do
  # `mix debt_ceiling` with a `:debt_tags` rule at the root of throwaway umbrellas. App `front` depends
  # on app `back`, and on a dependency that `back` does not have.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  setup {DebtCeiling.Test.TmpDir, :unique}

  @shared ~s(, build_path: "../../_build",) <>
            ~s( deps_path: "../../deps", lockfile: "../../mix.lock")

  @compute "Back.Pricing.compute/2"
  @fetch "Old.Client.fetch/3"

  @rows %{
    ["apps/back/lib/pricing.ex", "(tag)", @compute] => 1,
    ["apps/back/lib/report.ex", "Back.Report.sum/1", @compute] => 1,
    ["apps/front/lib/orders.ex", "Front.Orders.total/1", @compute] => 1,
    [".debt_ceiling.exs", "(tag)", @fetch] => 1,
    ["apps/front/lib/orders.ex", "Front.Orders.load/1", @fetch] => 1,
    # A dependency's own tag counts once it is called; `Old.Client.ping/1` is not.
    ["vendor/old/lib/client.ex", "(tag)", "Old.Client.put/1"] => 1,
    ["apps/front/lib/orders.ex", "Front.Orders.save/1", "Old.Client.put/1"] => 1
  }

  setup %{tmp_dir: dir} do
    write(dir, %{
      "mix.exs" => """
      defmodule Umbrella.MixProject do
        use Mix.Project
        def project, do: [apps_path: "apps", version: "0.1.0", prune_code_paths: false, deps: []]
      end
      """,
      ".debt_ceiling.exs" => """
      [
        rules: [debt_calls: [source: :debt_tags]],
        debt_tags: [{{Old.Client, :fetch, 1}, reason: "use Req"}]
      ]
      """,
      "vendor/old/mix.exs" => """
      defmodule Old.MixProject do
        use Mix.Project
        def project, do: [app: :old, version: "0.1.0", prune_code_paths: false]
      end
      """,
      "vendor/old/lib/client.ex" => """
      defmodule Old.Client do
        def fetch(url, opts \\\\ [], retries \\\\ 0), do: {url, opts, retries}

        @doc debt: [reason: "the dependency's own"]
        def put(url), do: url

        @doc debt: [reason: "nobody calls it"]
        def ping(url), do: url
      end
      """,
      "apps/back/mix.exs" => mix_exs(:back, @shared),
      "apps/front/mix.exs" =>
        mix_exs(
          :front,
          @shared <> ~s(, deps: [{:back, in_umbrella: true}, {:old, path: "../../vendor/old"}])
        ),
      "apps/back/lib/pricing.ex" => """
      defmodule Back.Pricing do
        @doc debt: [reason: "v1"]
        def compute(a, b), do: a * b
      end
      """,
      "apps/back/lib/report.ex" => """
      defmodule Back.Report do
        def sum(x), do: Back.Pricing.compute(x, 2)
      end
      """,
      "apps/front/lib/orders.ex" => """
      defmodule Front.Orders do
        def total(x), do: Back.Pricing.compute(x, 2)
        def load(url), do: Old.Client.fetch(url, [])
        def save(url), do: Old.Client.put(url)
      end
      """
    })

    :ok
  end

  defp run(dir, args, env \\ []) do
    {output, status} = mix(dir, args, nil, env)
    {status, output}
  end

  defp rows(dir) do
    {:ok, %Baseline{rows: rows}} = Baseline.read(dir, :debt_calls)
    rows
  end

  test "one count over all apps, with paths from the umbrella's root", %{tmp_dir: dir} do
    assert {0, output} = run(dir, ["debt_ceiling"])
    assert output =~ "new #{@compute}: 3"
    # One tag for the function with default arguments, though `back` cannot see that it has them.
    assert output =~ "new #{@fetch}: 2"
    assert rows(dir) == @rows

    # The compiler has the same count: no call is new to it.
    assert {0, output} = run(dir, ["compile", "--force"])
    assert output =~ "known call site"
    refute output =~ "now calls"
    refute output =~ "has no ceiling yet"

    write(dir, %{
      "apps/back/lib/more.ex" => """
      defmodule Back.More do
        def one, do: Back.Pricing.compute(1, 1)
      end
      """
    })

    assert {1, output} = run(dir, ["debt_ceiling", "--check"])
    assert output =~ "rose #{@compute}: 4 (baseline 3, the tag counts as one): v1."
    assert output =~ "apps/back/lib/more.ex Back.More.one/0 #{@compute}: 0 -> 1 (line 2)"
  end

  test "a deadline is for the tags of the project's apps and config, not for a dependency's", %{
    tmp_dir: dir
  } do
    edit = fn file, from, to ->
      path = Path.join(dir, file)
      File.write!(path, String.replace(File.read!(path), from, to))
    end

    edit.("apps/back/lib/pricing.ex", ~s("v1"), ~s("v1", until: ~D[2020-01-31]))
    own = ~s("the dependency's own", until: ~D[2020-01-31], on_due: :fail)
    edit.("vendor/old/lib/client.ex", ~s("the dependency's own"), own)
    edit.(".debt_ceiling.exs", "debt_tags:", "deadlines: [on_due: :fail], debt_tags:")

    assert {1, output} = run(dir, ["debt_ceiling"])
    # The report says it once, with both files; the compiler's lines are not said again.
    assert output =~
             "#{@compute} was due 2020-01-31 (" <>
               "#{Date.diff(Date.utc_today(), ~D[2020-01-31])} days ago): v1. 2 call sites in " <>
               "apps/back/lib/report.ex, apps/front/lib/orders.ex. Fails the run."

    refute output =~ "debt: Back.Report.sum/1 calls"

    # The dependency's date is still shown.
    assert {0, _} = run(dir, ["debt_ceiling.report", "--format", "json", "--out", "r.json"])

    assert %{"rules" => [%{"findings" => findings}]} =
             dir |> Path.join("r.json") |> File.read!() |> Jason.decode!()

    assert %{"data" => %{"until" => "2020-01-31"}} =
             Enum.find(
               findings,
               &(&1["key"] == ["vendor/old/lib/client.ex", "(tag)", "Old.Client.put/1"])
             )

    for args <- [[], ["--check"]] do
      assert {1, output} = run(dir, ["debt_ceiling" | args])
      assert output =~ "Overdue debt\n  #{@compute} was due 2020-01-31 ("
      assert output =~ "(apps/back/lib/pricing.ex:3) is overdue (deadlines: [on_due: :fail]): "
      refute output =~ "Old.Client.put/1"
    end

    # Nor does it matter what is wrong with it. A tag of the project's own decides.
    edit.("vendor/old/lib/client.ex", "~D[2020-01-31]", ~s("2020-01-31", since: 1))
    edit.("apps/back/lib/pricing.ex", "~D[2020-01-31]", "~D[2999-01-31]")
    assert {0, output} = run(dir, ["debt_ceiling"])
    assert output =~ "ok debt_calls"
    refute output =~ "problems"

    mine = ~s([{{Old.Client, :put, 1}, reason: "mine", until: ~D[2020-01-31]}, )
    edit.(".debt_ceiling.exs", "debt_tags: [", "debt_tags: " <> mine)
    assert {1, output} = run(dir, ["debt_ceiling"])
    assert output =~ "Overdue debt\n  Old.Client.put/1 was due 2020-01-31 ("
  end

  test "from an app's directory, the message names the umbrella's root", %{tmp_dir: dir} do
    app = Path.join(dir, "apps/back")

    for task <- [["debt_ceiling"], ["debt_ceiling.explain", "debt_calls"]] do
      assert {1, output} = run(app, task)

      assert output =~
               "No .debt_ceiling.exs found in apps/back, but the project it is part of has one: run " <>
                 "this in #{dir}."

      refute output =~ "Create one"
    end

    File.rm!(Path.join(dir, ".debt_ceiling.exs"))
    assert {1, output} = run(app, ["debt_ceiling"])
    assert output =~ "No .debt_ceiling.exs found. Run `mix igniter.install debt_ceiling`"
  end

  test "records gone from one app: every app is compiled once more", %{tmp_dir: dir} do
    assert {0, _} = run(dir, ["debt_ceiling"])
    File.rm_rf!(Path.join(dir, "_build/dev/debt_ceiling"))

    assert {0, output} = run(dir, ["debt_ceiling", "--check"])
    assert output =~ "3 files have no current call record; compiling again with --force"
    assert length(Regex.scan(~r/^Compiling \d+ files? \(\.ex\)/m, output)) == 2
  end

  # Mix may return the result of consolidating the protocols instead of the compile's.
  test "a forced compile that fails in one app is no count", %{tmp_dir: dir} do
    orders = File.read!(Path.join(dir, "apps/front/lib/orders.ex"))
    flag = Path.join(dir, "FLAG")
    raises = "  if File.exists?(#{inspect(flag)}), do: raise(\"flag\")\n  def load"

    consolidated =
      for app <- ["back", "front"], path = "apps/#{app}/mix.exs", into: %{} do
        mix_exs = File.read!(Path.join(dir, path))
        {path, String.replace(mix_exs, "consolidate_protocols: false,", "")}
      end

    write(
      dir,
      Map.put(
        consolidated,
        "apps/front/lib/orders.ex",
        String.replace(orders, "  def load", raises)
      )
    )

    assert {0, _} = run(dir, ["debt_ceiling"])
    assert rows(dir) == @rows

    for args <- [[], ["--check"]] do
      # The apps are up to date, so only the forced compile runs, and fails.
      File.rm_rf!(Path.join(dir, "_build/dev/debt_ceiling/calls"))
      File.write!(flag, "")

      assert {1, output} = run(dir, ["debt_ceiling" | args])
      assert output =~ "error: the project does not compile"
      assert rows(dir) == @rows

      File.rm!(flag)
      assert {0, _} = run(dir, ["debt_ceiling", "--check"])
    end
  end

  test "a config tag on a function that is not there is reported once", %{tmp_dir: dir} do
    config = File.read!(Path.join(dir, ".debt_ceiling.exs"))
    tag = "debt_tags: [{{Back.Pricing, :comput, 2}, reason: \"a typo\"}, "
    write(dir, %{".debt_ceiling.exs" => String.replace(config, "debt_tags: [", tag)})

    assert {0, output} = run(dir, ["debt_ceiling"])
    text = "debt_tags: the tag on Back.Pricing.comput/2 counts no calls"
    assert length(String.split(output, "note: " <> text)) == 2
    # The app that has the module, and the one that calls it.
    assert length(String.split(output, "debt: " <> text)) == 3
  end

  test "MIX_DEBUG=1 changes nothing", %{tmp_dir: dir} do
    assert {0, output} = run(dir, ["debt_ceiling"], [{"MIX_DEBUG", "1"}])
    assert output =~ "-> Running mix compile.debt_ceiling"
    assert rows(dir) == @rows
  end

  test "an app without the tracer fails the rule",
       %{tmp_dir: dir} do
    plain = String.replace(mix_exs(:back, @shared), "tracers: [DebtCeiling.Tracer]", "")
    write(dir, %{"apps/back/mix.exs" => plain})

    assert {1, output} = run(dir, ["debt_ceiling"])

    assert output =~
             "error: call records are missing for 2 files (apps/back/lib/pricing.ex, " <>
               "apps/back/lib/report.ex); is DebtCeiling.Tracer in"
  end

  test "the files of an app the umbrella leaves out are not compiled", %{tmp_dir: dir} do
    umbrella = File.read!(Path.join(dir, "mix.exs"))

    write(dir, %{
      "mix.exs" => String.replace(umbrella, ~s("apps",), ~s("apps", apps: [:back],))
    })

    assert {1, output} = run(dir, ["debt_ceiling"])

    assert output =~
             "error: 1 file of this rule is not compiled in this environment (dev), so its calls " <>
               "cannot be counted: apps/front/lib/orders.ex."
  end

  test "docs that cannot be read in one app fail the rule and leave the baseline as it was", %{
    tmp_dir: dir
  } do
    assert {0, _} = run(dir, ["debt_ceiling"])
    declared = File.read!(Path.join(dir, "apps/front/mix.exs"))
    undeclared = String.replace(declared, "{:back, in_umbrella: true}, ", "")

    for front <- [declared, undeclared] do
      write(dir, %{
        "apps/front/mix.exs" => front,
        "apps/back/mix.exs" => mix_exs(:back, @shared, ", docs: false")
      })

      for args <- [["debt_ceiling"], ["debt_ceiling", "--check"], ["debt_ceiling.update"]] do
        assert {1, output} = run(dir, args)
        assert output =~ "error: docs are disabled for back; debt tags cannot be read"
        refute output =~ "gone"
        assert rows(dir) == @rows
      end
    end
  end
end
