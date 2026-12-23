defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaTest do
  # Compiles throwaway umbrellas with a `mix` of their own. App `front` depends on app `back`, so `back`
  # is always compiled first.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  setup {DebtCeiling.Test.TmpDir, :unique}

  @shared ~s(, build_path: "../../_build",) <>
            ~s( deps_path: "../../deps", lockfile: "../../mix.lock")

  @untagged """
  defmodule Back.Pricing do
    def compute(a, b), do: a * b
  end
  """

  @tagged String.replace(@untagged, "  def", "  @doc debt: [reason: \"v1\"]\n  def",
            global: false
          )

  @caller """
  defmodule Front.Orders do
    def total(x), do: Back.Pricing.compute(x, 2)
  end
  """

  @callee "Back.Pricing.compute/2"
  @remedy " If it stays undecided, add the :debt_ceiling compiler and the tracer to that app."
  @tag_row ["apps/back/lib/pricing.ex", "(tag)", @callee]
  @front_row ["apps/front/lib/orders.ex", "Front.Orders.total/1", @callee]

  defp umbrella(dir, files) do
    write(
      dir,
      Map.merge(
        %{
          "mix.exs" => """
          defmodule Umbrella.MixProject do
            use Mix.Project
            def project, do: [apps_path: "apps", version: "0.1.0", deps: []]
          end
          """,
          ".debt_ceiling.exs" => "[]",
          "apps/back/mix.exs" => mix_exs(:back, @shared),
          "apps/front/mix.exs" =>
            mix_exs(:front, @shared <> ", deps: [{:back, in_umbrella: true}]"),
          "apps/back/lib/pricing.ex" => @tagged,
          "apps/front/lib/orders.ex" => @caller
        },
        files
      )
    )
  end

  defp baseline(dir, rows),
    do: :ok = Baseline.write(dir, %Baseline{rule: :debt_calls, rows: Map.new(rows)})

  defp compile(dir, args \\ []) do
    {output, status} = mix(dir, ["compile" | args])
    {status, debt_lines(output), output}
  end

  test "a tag added to one app finds the calls in another that did not change", %{tmp_dir: dir} do
    umbrella(dir, %{"apps/back/lib/pricing.ex" => @untagged})
    assert {0, [], _} = compile(dir)

    write(dir, %{"apps/back/lib/pricing.ex" => @tagged})
    assert {0, [line], _} = compile(dir)

    assert line =~
             "debt: #{@callee} is tagged as debt (v1) and has no ceiling yet: 1 call site in front"

    # The files and rows are relative to the umbrella's root, from an app's directory too.
    baseline(dir, [{@tag_row, 1}])

    raised =
      "debt: Front.Orders.total/1 now calls #{@callee} (v1).\n  This raises its ceiling 1 -> 2."

    assert {0, [^raised], _} = compile(dir)
    assert {0, [^raised], _} = compile(Path.join(dir, "apps/front"))

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, [], _} = compile(dir)
  end

  test "the ceiling is the whole umbrella's, also before the other apps are compiled", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/report.ex" => """
      defmodule Back.Report do
        def sum(x), do: Back.Pricing.compute(x, 2)
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])

    new = "debt: Back.Report.sum/1 now calls #{@callee} (v1).\n  "

    undecided =
      new <>
        "Whether this raises its ceiling of 2 is not decided until apps/front/lib/orders.ex compiles." <>
        @remedy

    raised = new <> "This raises its ceiling 2 -> 3."

    assert {0, [^undecided, ^raised, "debt: 1 known call site" <> _], _} = compile(dir)
    assert {0, [^raised], _} = compile(dir)
  end

  test "a new strict call fails also when a file of another app rescued a module of its own", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/pricing.ex" => String.replace(@tagged, "[reason", "[strict: true, reason"),
      "apps/back/lib/optional.ex" => """
      try do
        defmodule Back.Optional do
          def price(x), do: Back.Pricing.compute(x, 2)
          raise "not here"
        end
      rescue
        RuntimeError -> :ok
      end
      """
    })

    baseline(dir, [
      {@tag_row, 1},
      {["apps/back/lib/optional.ex", "Back.Optional.price/1", @callee], 1}
    ])

    raised =
      "debt: Front.Orders.total/1 now calls #{@callee} (v1).\n  This raises its ceiling 2 -> 3."

    # From nothing, and when only the check runs again.
    for _ <- 1..2 do
      assert {1, lines, _} = compile(dir, ["--warnings-as-errors"])
      assert raised in lines
      refute Enum.any?(lines, &(&1 =~ "not decided"))
    end
  end

  describe "a new strict call while a file of an app compiled later changed" do
    @strict String.replace(@tagged, "[reason", "[strict: true, reason")
    @report String.replace(@caller, "Front.Orders", "Back.Report")
    @new "debt: Back.Report.total/1 now calls #{@callee} (v1).\n  "
    @undecided @new <>
                 "Whether this raises its ceiling of 2 is not decided until " <>
                 "apps/front/lib/orders.ex compiles." <> @remedy
    @raised @new <> "This raises its ceiling 2 -> 3."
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

  # App `attic` calls app `vault`, which it does not declare and which is compiled last.
  @last @shared <> ", deps: [{:attic, in_umbrella: true}, {:front, in_umbrella: true}]"
  @attic """
  defmodule Attic do
    @compile {:no_warn_undefined, [Old, Vault]}
    def run, do: Old.go()
  end
  """

  describe "a strict tag of an app that is not declared, compiled later" do
    @old """
    defmodule Old do
      @doc debt: [strict: true, reason: "old"]
      def go, do: :ok
    end
    """

    @old_untagged String.replace(@old, ~r/  @doc.*\n/, "")
    @old_new "debt: Attic.run/0 now calls Old.go/0 (old).\n  "

    setup %{tmp_dir: dir} do
      umbrella(dir, %{
        "apps/attic/mix.exs" => mix_exs(:attic, @shared),
        "apps/attic/lib/attic.ex" => @attic,
        "apps/vault/mix.exs" => mix_exs(:vault, @last),
        "apps/vault/lib/old.ex" => @old
      })

      baseline(dir, [
        {@tag_row, 1},
        {@front_row, 1},
        {["apps/vault/lib/old.ex", "(tag)", "Old.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)
      raised = @old_new <> "This raises its ceiling 1 -> 2."
      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
      %{raised: raised}
    end

    test "is undecided while its file changed, and gone with the tag", %{tmp_dir: dir} do
      write(dir, %{"apps/vault/lib/old.ex" => @old_untagged})

      undecided =
        @old_new <>
          "Whether this raises its ceiling of 1 is not decided until apps/vault/lib/old.ex compiles." <>
          @remedy

      assert {0, [^undecided], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "still fails when its file changed and kept the tag", %{tmp_dir: dir, raised: raised} do
      write(dir, %{"apps/vault/lib/old.ex" => "# Changed.\n" <> @old})

      assert {1, [@old_new <> "Whether" <> _, ^raised, _failed], _} =
               compile(dir, ["--warnings-as-errors"])

      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is undecided when its file is gone", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))
      write(dir, %{"apps/vault/lib/new.ex" => "defmodule New do\nend\n"})

      undecided =
        @old_new <>
          "Whether this raises its ceiling of 1 is not decided until vault compiles." <> @remedy

      assert {0, [^undecided], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is not read from there when the module moved to another app", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))

      write(dir, %{
        "apps/attic/lib/attic.ex" => "defmodule Attic do\nend\n",
        "apps/back/lib/old.ex" => @old_untagged,
        "apps/front/lib/run.ex" => String.replace(@attic, "Attic", "Front.Run"),
        "apps/vault/lib/new.ex" => "defmodule New do\nend\n"
      })

      # Elixir warns that the module is defined twice.
      assert {0, [], _} = compile(Path.join(dir, "apps/back"))
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is not read from there when the module moved to an app not declared either", %{
      tmp_dir: dir
    } do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))

      write(dir, %{
        "apps/vault/lib/new.ex" => "defmodule New do\nend\n",
        "apps/well/mix.exs" => mix_exs(:well, @shared),
        "apps/well/lib/old.ex" => @old_untagged
      })

      # Both apps have the module now.
      assert {0, [], _} = compile(Path.join(dir, "apps/well"))
      assert File.exists?(Path.join(dir, "_build/dev/lib/vault/ebin/Elixir.Old.beam"))
      assert {0, [], _} = compile(Path.join(dir, "apps/attic"), ["--warnings-as-errors"])
    end
  end

  # The dependency `legacy` is in the umbrella's `_build`, but only some apps declare it.
  describe "a strict call of a dependency that not every app declares" do
    @legacy_dep "{:legacy, path: \"../../legacy\"}"

    defp legacy(dir, apps, config, source, call) do
      files =
        for {app, deps, calls?} <- apps,
            {file, content} <- app_files(app, deps, calls? && call),
            into: %{} do
          {"apps/#{app}/#{file}", content}
        end

      umbrella(
        dir,
        Map.merge(files, %{
          ".debt_ceiling.exs" => config,
          "legacy/mix.exs" => """
          defmodule Legacy.MixProject do
            use Mix.Project
            def project, do: [app: :legacy, version: "0.1.0", prune_code_paths: false]
          end
          """,
          "legacy/lib/legacy.ex" => source
        })
      )

      for app <- ["back", "front"], do: File.rm_rf!(Path.join([dir, "apps", app]))
    end

    defp app_files(app, deps, call) do
      deps =
        Enum.map(deps, &if(&1 == :legacy, do: @legacy_dep, else: "{:#{&1}, in_umbrella: true}"))

      module = Macro.camelize(to_string(app))

      %{
        "mix.exs" => mix_exs(app, @shared <> ", deps: [#{Enum.join(deps, ", ")}]"),
        "lib/#{app}.ex" =>
          "defmodule #{module} do\n  @compile {:no_warn_undefined, Legacy}\n  def run, do: #{call || ":ok"}\nend\n"
      }
    end

    @doc_tagged """
    defmodule Legacy do
      @doc debt: [strict: true, reason: "old"]
      def get(url, headers \\\\ [], opts \\\\ []), do: {url, headers, opts}
    end
    """
    @config_tag ~s([debt_tags: [{{Legacy, :get, 2}, strict: true, reason: "old"}]])

    for {name, config, source, tag_file} <- [
          {"a doc tag", "[]", @doc_tagged, "legacy/lib/legacy.ex"},
          {"a config tag, with default arguments", @config_tag,
           String.replace(@doc_tagged, ~r/  @doc.*\n/, ""), ".debt_ceiling.exs"}
        ] do
      @case {config, source, tag_file}

      test "is decided past an app that does not: #{name}", %{tmp_dir: dir} do
        {config, source, tag_file} = @case
        apps = [{:one, [:legacy], true}, {:two, [:one], false}, {:three, [:legacy, :two], true}]
        # Two has the dependency through one; four has it in no way.
        legacy(dir, apps ++ [{:four, [], false}], config, source, "Legacy.get(1, [])")
        three = ["apps/three/lib/three.ex", "Three.run/0", "Legacy.get/3"]
        baseline(dir, [{[tag_file, "(tag)", "Legacy.get/3"], 1}, {three, 1}])
        assert_decided(dir, "One.run/0", "This raises its ceiling 2 -> 3")
      end

      # Mix compiles `other` before `mid`, and after it when it depends on `xx`.
      for {order, more} <- [before: [], after: [:xx]] do
        @apps [{:mid, [:legacy], true}, {:other, more, true}] ++ Enum.map(more, &{&1, [], false})

        test "is decided when the other callers do not and come #{order}: #{name}", %{
          tmp_dir: dir
        } do
          {config, source, tag_file} = @case
          legacy(dir, @apps, config, source, "Legacy.get(1, [])")
          tag = {[tag_file, "(tag)", "Legacy.get/3"], 1}
          other = {["apps/other/lib/other.ex", "Other.run/0", "Legacy.get/3"], 1}

          baseline(dir, [tag, other])
          output = assert_decided(dir, "Mid.run/0", "This raises its ceiling 2 -> 3")
          order = ~r/==> (mid|other)$/m |> Regex.scan(output) |> Enum.map(&List.last/1)

          assert order ==
                   if(unquote(order) == :after, do: ["mid", "other"], else: ["other", "mid"])

          baseline(dir, [tag, other, {["apps/mid/lib/gone.ex", "Gone.run/0", "Legacy.get/3"], 1}])
          File.rm_rf!(Path.join(dir, "_build"))
          moved = "debt: Mid.run/0 now calls Legacy.get/3 (old).\n  "

          for _run <- 1..2 do
            assert {0, lines, _} = compile(dir, ["--warnings-as-errors"])

            assert Enum.count(lines, &String.starts_with?(&1, moved <> "Its ceiling of 3 holds")) ==
                     1
          end
        end
      end
    end

    # From nothing, and again; returns the first compile's output.
    defp assert_decided(dir, caller, effect) do
      line = "debt: #{caller} now calls Legacy.get/3 (old).\n  #{effect}"

      [first, _again] =
        for _run <- 1..2 do
          assert {1, lines, output} = compile(dir, ["--warnings-as-errors"])
          assert Enum.count(lines, &String.starts_with?(&1, line)) == 1
          output
        end

      first
    end
  end

  # Mix leaves the compiled modules of a package or app that is gone in `_build`.
  describe "a package or an app that was replaced" do
    @go_tagged "defmodule Legacy do\n  @doc debt: [strict: true, reason: \"old\"]\n  def go, do: :ok\nend\n"
    @go_untagged "defmodule Legacy do\n  def go, do: :ok\nend\n"

    defp package(name, source) do
      %{
        "#{name}/mix.exs" => """
        defmodule #{Macro.camelize(name)}.MixProject do
          use Mix.Project
          def project, do: [app: :#{name}, version: "0.1.0", prune_code_paths: false]
        end
        """,
        "#{name}/lib/legacy.ex" => source
      }
    end

    defp package_dep(name), do: @shared <> ~s(, deps: [{:#{name}, path: "../../#{name}"}])

    defp calls(module, count) do
      functions = for n <- 1..count//1, do: "  def run#{n}, do: Legacy.go()\n"
      "defmodule #{module} do\n  @compile {:no_warn_undefined, Legacy}\n#{functions}end\n"
    end

    test "does not judge the calls of an app that does not declare it", %{tmp_dir: dir} do
      umbrella(dir, Map.merge(package("aold", @go_tagged), package("zfork", @go_untagged)))

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("aold")),
        "apps/front/mix.exs" => mix_exs(:front, @shared),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 1)
      })

      legacy_rows = [
        {["aold/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1},
        {["apps/front/lib/orders.ex", "Front.Orders.run1/0", "Legacy.go/0"], 1}
      ]

      baseline(dir, [{@tag_row, 1} | legacy_rows])
      assert {0, _, _} = compile(dir)

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("zfork")),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 3)
      })

      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
      assert File.dir?(Path.join(dir, "_build/dev/lib/aold"))

      # Nor without a ceiling, and nor from nothing.
      baseline(dir, [{@tag_row, 1}])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
      File.rm_rf!(Path.join(dir, "_build"))
      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
    end

    test "does not judge a call after an app was renamed", %{tmp_dir: dir} do
      umbrella(dir, %{
        "apps/attic/mix.exs" => mix_exs(:attic, @shared),
        "apps/attic/lib/attic.ex" => calls("Attic", 0),
        "apps/vault/mix.exs" => mix_exs(:vault, @last),
        "apps/vault/lib/legacy.ex" => @go_tagged
      })

      baseline(dir, [
        {@tag_row, 1},
        {@front_row, 1},
        {["apps/vault/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)
      File.rename!(Path.join(dir, "apps/vault"), Path.join(dir, "apps/crypt"))

      write(dir, %{
        "apps/crypt/mix.exs" => mix_exs(:crypt, @last),
        "apps/crypt/lib/legacy.ex" => @go_untagged,
        "apps/attic/lib/attic.ex" => calls("Attic", 2)
      })

      for _run <- 1..2, do: assert({0, [], _} = compile(dir, ["--warnings-as-errors"]))
      assert File.dir?(Path.join(dir, "_build/dev/lib/vault"))
      File.rm_rf!(Path.join(dir, "_build"))
      assert {0, ["debt: 1 known" <> _], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "does not settle the pending call of an app that declares its successor", %{tmp_dir: dir} do
      umbrella(dir, Map.merge(package("aold", @go_untagged), package("znew", @go_tagged)))

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("aold")),
        "apps/back/lib/run.ex" => calls("Back.Run", 0),
        "apps/xx/mix.exs" => mix_exs(:xx, @shared),
        "apps/xx/lib/xx.ex" => "defmodule Xx do\nend\n",
        "apps/front/mix.exs" => mix_exs(:front, @shared <> ", deps: [{:xx, in_umbrella: true}]"),
        "apps/front/lib/orders.ex" => calls("Front.Orders", 1)
      })

      baseline(dir, [
        {@tag_row, 1},
        {["znew/lib/legacy.ex", "(tag)", "Legacy.go/0"], 1},
        {["apps/front/lib/orders.ex", "Front.Orders.run1/0", "Legacy.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)

      write(dir, %{
        "apps/back/mix.exs" => mix_exs(:back, package_dep("znew")),
        "apps/back/lib/run.ex" => calls("Back.Run", 1),
        "apps/front/lib/orders.ex" => "# Changed.\n" <> calls("Front.Orders", 1)
      })

      new = "debt: Back.Run.run1/0 now calls Legacy.go/0 (old).\n  "
      raised = new <> "This raises its ceiling 2 -> 3."

      assert {1,
              [
                "debt: Back.Run.run1/0 now calls Legacy.go/0 (old).\n  Whether" <> _,
                ^raised,
                _failed
              ], output} =
               compile(dir, ["--warnings-as-errors"])

      assert output =~ ~r/==> back.*==> front/s
      assert File.dir?(Path.join(dir, "_build/dev/lib/aold"))
      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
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

  # The debt rule's source, defined by the config itself when the package has none of that name.
  @rule """
  unless Code.ensure_loaded?(DebtCeiling.Sources.DebtTags) do
    defmodule DebtCeiling.Sources.DebtTags do
      def findings(_ctx, _opts), do: {:ok, []}
    end
  end

  [rules: [debt_calls: [source: DebtCeiling.Sources.DebtTags, policy: :ceiling]]]
  """

  # Vault is compiled after the app that calls it, attic, which does not declare it.
  defp undeclared(vault) do
    %{
      ".debt_ceiling.exs" => @rule,
      "apps/attic/mix.exs" => mix_exs(:attic, @shared),
      "apps/attic/lib/attic.ex" => String.replace(@attic, "Old.go", "Vault.go"),
      "apps/vault/mix.exs" => vault,
      "apps/vault/lib/vault.ex" => "defmodule Vault do\n  def go, do: :ok\nend\n"
    }
  end

  @missing "debt: docs are missing for Vault in vault; debt tags cannot be read. " <>
             "Compile vault with docs: remove docs: false from its elixirc_options " <>
             "if it is there, then run mix compile --force"

  test "missing docs of an app that is not declared are told once", %{tmp_dir: dir} do
    umbrella(dir, undeclared(mix_exs(:vault, @last, ", docs: false")))
    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])

    # Nothing of vault is there yet when attic is checked, so vault says it.
    disabled =
      "debt: docs are disabled for vault; debt tags cannot be read. Turn docs on in its " <>
        "elixirc_options for this environment, or comment out the :debt_tags rule in .debt_ceiling.exs"

    assert {0, [^disabled, "debt: 1 known call site" <> _], _} = compile(dir)
    assert {0, [@missing], _} = compile(dir)

    # Fixed, which attic sees one compile later.
    write(dir, undeclared(mix_exs(:vault, @last)))
    assert {0, [@missing], _} = compile(dir)
    assert {0, [], _} = compile(dir)
  end

  test "missing docs of an app that is not declared are told in a compile of the calling app only",
       %{tmp_dir: dir} do
    umbrella(dir, undeclared(mix_exs(:vault, @last, ", docs: false")))
    assert {0, _, _} = compile(dir)

    attic = Path.join(dir, "apps/attic")
    assert {0, [@missing], _} = compile(attic, ["--warnings-as-errors"])
  end

  test "missing docs of an app that is not declared are told when it no longer has the compiler",
       %{
         tmp_dir: dir
       } do
    vault = mix_exs(:vault, @last, ", docs: false")
    umbrella(dir, undeclared(vault))
    assert {0, _, _} = compile(dir)

    write(dir, undeclared(String.replace(vault, " ++ [:debt_ceiling]", "")))

    for from <- [dir, dir, Path.join(dir, "apps/attic")] do
      # Which of attic and front Mix compiles first depends on the Elixir version.
      assert {0, lines, _} = compile(from, ["--warnings-as-errors"])
      assert Enum.count(lines, &(&1 == @missing)) == 1
    end
  end

  test "a call into an app that the calling app does not declare is found", %{tmp_dir: dir} do
    umbrella(dir, %{"apps/front/mix.exs" => mix_exs(:front, @shared)})
    # The undeclared app may be compiled later, so the first compile may not see its tags.
    assert {0, _, _} = compile(dir)

    assert {0, [line], _} = compile(dir)

    assert line =~
             "debt: #{@callee} is tagged as debt (v1) and has no ceiling yet: 1 call site in front"
  end

  test "the config is evaluated in the umbrella's root, as mix debt_ceiling does", %{tmp_dir: dir} do
    umbrella(dir, %{
      ".debt_ceiling.exs" => ~S|[debt_tags: [{Back.Pricing, reason: File.read!("reason.txt")}]]|,
      "reason.txt" => "from a file"
    })

    assert {0, lines, _} = compile(dir)
    assert Enum.any?(lines, &(&1 =~ "debt: Back.Pricing is tagged as debt (from a file)"))
  end

  test "a config naming a source of an app not compiled yet is not a problem", %{tmp_dir: dir} do
    umbrella(dir, %{
      ".debt_ceiling.exs" => "[rules: [own: [source: Front.Source, policy: :signal]]]",
      "apps/front/lib/source.ex" => """
      defmodule Front.Source do
        def findings(_ctx, _opts), do: {:ok, []}
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
  end

  test "missing docs are told once per app, by the app itself or, without the compiler, its caller",
       %{
         tmp_dir: dir
       } do
    no_docs = mix_exs(:back, @shared, ", docs: false")
    umbrella(dir, %{"apps/back/mix.exs" => no_docs, ".debt_ceiling.exs" => @rule})

    disabled =
      "debt: docs are disabled for back; debt tags cannot be read. Turn docs on in its " <>
        "elixirc_options for this environment, or comment out the :debt_tags rule in .debt_ceiling.exs"

    assert {0, [^disabled], _} = compile(dir)
    assert {0, [^disabled], _} = compile(dir)

    write(dir, %{"apps/back/mix.exs" => String.replace(no_docs, " ++ [:debt_ceiling]", "")})
    assert {0, ["debt: docs are missing for Back.Pricing in back; " <> _], _} = compile(dir)

    # Without a rule that counts debt tags it does not matter.
    write(dir, %{".debt_ceiling.exs" => "[]"})
    assert {0, [], _} = compile(dir)
  end
end
