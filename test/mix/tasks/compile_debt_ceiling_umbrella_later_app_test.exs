defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaLaterAppTest do
  # New strict calls that an app compiled later may turn into a move, or the other way round.
  use DebtCeiling.Test.UmbrellaCase, async: true

  describe "a new strict call while a file of an app compiled later changed" do
    @strict String.replace(@tagged, "[reason", "[strict: true, reason")
    @report String.replace(@caller, "Front.Orders", "Back.Report")
    @new "debt: Back.Report.total/1 now calls #{@callee} (v1).\n  "
    @undecided @new <>
                 "Whether this raises its ceiling of 2 is not decided until " <>
                 "apps/front/lib/orders.ex compiles." <> @remedy
    @raised @new <> "This raises its ceiling 2 -> 3 (the tag counts as one)."
    @holds @new <>
             "Its ceiling of 2 holds; run mix debt_ceiling to update " <>
             ".debt_ceiling/debt_calls.txt."

    setup %{tmp_dir: dir} do
      umbrella(dir, %{"apps/back/lib/pricing.ex" => @strict})
      baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
      assert {0, _, _} = compile(dir)
      write(dir, %{"apps/back/lib/report.ex" => @report})
      :ok
    end

    test "is a rise when that file keeps its call: the later app says so", %{tmp_dir: dir} do
      write(dir, %{"apps/front/lib/orders.ex" => "# Changed.\n" <> @caller})

      assert {1, [@undecided, @raised, "debt: 1 new call of tagged code fails" <> _ | _], output} =
               compile(dir, ["--warnings-as-errors"])

      assert output =~ "==> front"

      # Everything is compiled now, so the app of the call decides, and says it once.
      assert {0, [@raised], _} = compile(dir)

      assert {1, [@raised, "debt: 1 new call of tagged code fails" <> _], _} =
               compile(dir, ["--warnings-as-errors"])
    end

    test "is a move when that file lost its call", %{tmp_dir: dir} do
      write(dir, %{"apps/front/lib/orders.ex" => "defmodule Front.Orders do\nend\n"})
      assert {0, [@undecided, @holds], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [@holds], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "stays undecided while that app is not compiled", %{tmp_dir: dir} do
      write(dir, %{"apps/front/lib/orders.ex" => "# Changed.\n" <> @caller})
      back = Path.join(dir, "apps/back")

      assert {0, [@undecided], _} = compile(back, ["--warnings-as-errors"])
      assert {0, [@undecided], _} = compile(back, ["--warnings-as-errors"])
      assert {1, [@undecided, _raised, _failed | _], _} = compile(dir, ["--warnings-as-errors"])
    end
  end

  # From nothing, the calls of the apps compiled later are not known: the last app decides.
  test "a strict call moved to an earlier app is a move in a compile from nothing", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/pricing.ex" => @strict,
      "apps/back/lib/report.ex" => @report,
      "apps/front/lib/orders.ex" => "defmodule Front.Orders do\nend\n"
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, [@undecided, @holds], _} = compile(dir, ["--warnings-as-errors"])
    assert {0, [@holds], _} = compile(dir, ["--warnings-as-errors"])
  end

  describe "a new strict call while a later app's calls are not known" do
    setup %{tmp_dir: dir} do
      umbrella(dir, %{"apps/back/lib/pricing.ex" => @strict})
      baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
      assert {0, _, _} = compile(dir)
      :ok
    end

    test "as its file failed to compile and was fixed", %{tmp_dir: dir} do
      typo = String.replace(@caller, "do\n  def", "do\n  use Typo\n  def", global: false)
      write(dir, %{"apps/front/lib/orders.ex" => typo})
      assert {1, _, _} = compile(dir)

      write(dir, %{
        "apps/back/lib/report.ex" => @report,
        "apps/front/lib/orders.ex" => "# Fixed.\n" <> @caller
      })

      assert {1, [@undecided, @raised, _failed | _], _} =
               compile(dir, ["--warnings-as-errors"])

      assert {1, [@raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "as its file failed to compile for a reason in the earlier app", %{tmp_dir: dir} do
      uses = String.replace(@caller, "do\n  def", "do\n  use Back.Helper\n  def", global: false)
      write(dir, %{"apps/front/lib/orders.ex" => uses})
      assert {1, _, _} = compile(dir)

      # The file is as it was when it failed, so its record is of this content.
      write(dir, %{
        "apps/back/lib/report.ex" => @report,
        "apps/back/lib/helper.ex" =>
          "defmodule Back.Helper do\n  defmacro __using__(_), do: nil\nend\n"
      })

      assert {1, [@undecided, @raised, _failed | _], _} =
               compile(dir, ["--warnings-as-errors"])

      assert {1, [@raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "as its file was renamed", %{tmp_dir: dir} do
      File.rename!(
        Path.join(dir, "apps/front/lib/orders.ex"),
        Path.join(dir, "apps/front/lib/orders2.ex")
      )

      write(dir, %{"apps/back/lib/report.ex" => @report})
      undecided = String.replace(@undecided, "orders.ex", "orders2.ex")

      # The renamed file's own call is new at its place too.
      assert {0, [^undecided], _} =
               compile(Path.join(dir, "apps/back"), ["--warnings-as-errors"])

      assert {1, [^undecided, @raised, "debt: Front.Orders.total/1 now calls " <> _, failed], _} =
               compile(dir, ["--warnings-as-errors"])

      assert failed =~ "debt: 2 new calls of tagged code fail this compile"
    end
  end

  test "a later app's decision comes once, not from each app after it", %{tmp_dir: dir} do
    depends = fn app, dep ->
      mix_exs(app, @shared <> ", deps: [{:#{dep}, in_umbrella: true}]")
    end

    umbrella(dir, %{
      "apps/later/mix.exs" => depends.(:later, :front),
      "apps/latest/mix.exs" => depends.(:latest, :later),
      "apps/later/lib/later.ex" => "defmodule Later do\nend\n",
      "apps/latest/lib/latest.ex" => "defmodule Latest do\nend\n"
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, _, _} = compile(dir)

    write(dir, %{
      "apps/back/lib/report.ex" => @report,
      "apps/front/lib/orders.ex" => "# Changed.\n" <> @caller
    })

    assert {0, [@undecided, @raised, "debt: 1 known call site" <> _], _} = compile(dir)

    write(dir, %{"apps/front/lib/orders.ex" => "defmodule Front.Orders do\nend\n"})
    assert {0, [@undecided, @holds], _} = compile(dir)
  end

  describe "warnings as errors for some apps only" do
    setup %{tmp_dir: dir} do
      umbrella(dir, %{"apps/back/lib/pricing.ex" => @strict})
      baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
      assert {0, _, _} = compile(dir)

      write(dir, %{
        "apps/back/lib/report.ex" => @report,
        "apps/front/lib/orders.ex" => "# Changed.\n" <> @caller
      })

      :ok
    end

    # Mix compiles a dependency with --no-warnings-as-errors.
    test "from an app's directory, its dependency's new call fails no run", %{tmp_dir: dir} do
      front = Path.join(dir, "apps/front")

      assert {0, [@undecided, @raised, "debt: 1 known" <> _], _} =
               compile(front, ["--warnings-as-errors"])

      assert {0, [@raised], _} = compile(front, ["--warnings-as-errors"])
      assert {1, [@raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "an app's own option decides for its calls, whichever app says so", %{tmp_dir: dir} do
      write(dir, %{"apps/back/mix.exs" => mix_exs(:back, @shared, ", warnings_as_errors: true")})
      assert {1, [@undecided, @raised, _failed | _], _} = compile(dir)
      assert {1, [@raised, _failed], _} = compile(dir)
    end
  end

  describe "counted files that an app does not compile in this environment" do
    @orders_moved %{
      "apps/back/lib/report.ex" => @report,
      "apps/front/lib/orders.ex" => "defmodule Front.Orders do\nend\n"
    }

    setup %{tmp_dir: dir} do
      umbrella(
        dir,
        Map.merge(@orders_moved, %{
          ".debt_ceiling.exs" => ~s([paths: ["apps"]]),
          "apps/back/lib/pricing.ex" => @strict
        })
      )

      baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    end

    test "are waited for only until that app was checked", %{tmp_dir: dir} do
      write(dir, %{"apps/front/test/support/case.ex" => "defmodule Front.Case do\nend\n"})
      assert {0, [@new <> "Whether" <> _, @holds], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [@new <> "Whether" <> _, @holds], _} = compile(dir, ["--warnings-as-errors"])

      back = Path.join(dir, "apps/back")
      assert {0, [undecided], _} = compile(back, ["--warnings-as-errors"])
      assert undecided =~ "is not decided until apps/front/test/support/case.ex compiles."
    end

    test "are not waited for in the app of the call", %{tmp_dir: dir} do
      write(dir, %{"apps/back/test/support/case.ex" => "defmodule Back.Case do\nend\n"})
      assert {0, [@undecided, @holds], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [@holds], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [@holds], _} = compile(Path.join(dir, "apps/back"), ["--warnings-as-errors"])
    end

    test "outside every app are waited for until all apps were checked", %{tmp_dir: dir} do
      write(dir, %{
        ".debt_ceiling.exs" => ~s([paths: ["apps", "shared"]]),
        "shared/case.ex" => "defmodule Shared.Case do\nend\n"
      })

      assert {0, [@new <> "Whether" <> _, @holds], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [@new <> "Whether" <> _, @holds], _} = compile(dir, ["--warnings-as-errors"])
    end
  end

  # The known limit of judging by the current records: a file's content does not tell that a macro it
  # uses has changed.
  test "a strict call added while a macro of its app stops making a later app's call has a way out",
       %{
         tmp_dir: dir
       } do
    macro = fn body ->
      "defmodule Back.Macros do\n  defmacro price(x), do: quote(do: #{body})\nend\n"
    end

    umbrella(dir, %{
      "apps/back/lib/pricing.ex" => @strict,
      "apps/back/lib/macros.ex" => macro.("Back.Pricing.compute(unquote(x), 2)"),
      "apps/front/lib/orders.ex" => """
      defmodule Front.Orders do
        require Back.Macros
        def total(x), do: Back.Macros.price(x)
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, _, _} = compile(dir, ["--warnings-as-errors"])

    # Mix compiles front again only if back was compiled in a later second than front: on a fast machine
    # both can happen in the same one.
    [manifest] =
      Path.wildcard(Path.join(dir, "_build/*/lib/front/.mix/compile.elixir"), match_dot: true)

    File.touch!(manifest, System.os_time(:second) - 60)

    write(dir, %{
      "apps/back/lib/report.ex" => @report,
      "apps/back/lib/macros.ex" => macro.("unquote(x)")
    })

    for args <- [[], ["--force"]] do
      assert {1, [@raised, failed], _} = compile(dir, ["--warnings-as-errors" | args])

      assert failed =~
               "\n  If an app compiled later has just lost calls, run mix compile --no-warnings-as-errors once."
    end

    assert {0, [@raised], _} = compile(dir, ["--no-warnings-as-errors"])
    assert {0, [@holds], _} = compile(dir, ["--warnings-as-errors"])
  end
end
