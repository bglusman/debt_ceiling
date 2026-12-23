defmodule Mix.Tasks.DebtCeiling.InstallTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  alias DebtCeiling.{Config, Runner}
  alias Mix.Tasks.DebtCeiling.Install

  @workflow ".github/workflows/debt_ceiling.yml"
  @compilers "if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: [])"
  @tracers "if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])"

  defp install(files \\ %{}, argv \\ []) do
    [files: files] |> test_project() |> Igniter.compose_task("debt_ceiling.install", argv)
  end

  defp content(igniter, path),
    do: igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

  # With one space for each run of white space: where the formatter breaks a line is not the point.
  defp flat(igniter, path), do: igniter |> content(path) |> String.replace(~r/\s+/, " ")

  defp mix_exs(project, functions \\ "") do
    """
    defmodule Test.MixProject do
      use Mix.Project

      def project do
        [
          app: :test,
          version: "0.1.0",
          deps: deps()#{project}
        ]
      end

      defp deps do
        [
          {:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false}
        ]
      end
    #{functions}
    end
    """
  end

  defp umbrella(apps, root \\ "") do
    root = """
    defmodule Umbrella.MixProject do
      use Mix.Project

      def project do
        [apps_path: "apps", version: "0.1.0", deps: deps()#{root}]
      end

      defp deps do
        [{:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false}]
      end
    end
    """

    apps
    |> Map.new(fn {name, mix_exs} -> {"apps/#{name}/mix.exs", mix_exs} end)
    |> Map.put("mix.exs", root)
  end

  defp app(name, project, deps \\ "[]") do
    """
    defmodule #{name}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{String.downcase(name)},
          version: "0.1.0",
          build_path: "../../_build",
          deps_path: "../../deps",
          lockfile: "../../mix.lock",
          deps: deps()#{project}
        ]
      end

      defp deps do
        #{deps}
      end
    end
    """
  end

  describe "the dependency" do
    # As `mix igniter.install` does with what `info/2` says.
    defp with_options(dep, argv \\ []) do
      mix_exs = String.replace(mix_exs(""), ~r/\{:debt_ceiling, .*\}/, dep)
      igniter = test_project(files: %{"mix.exs" => mix_exs})
      # `only:` would be written first, which breaks `mix.exs`.
      assert %{only: nil, dep_opts: options} = Install.info(argv, "igniter.install")

      options
      |> Enum.reduce(igniter, fn {key, value}, igniter ->
        Igniter.Project.Deps.set_dep_option(igniter, :debt_ceiling, key, value)
      end)
      |> flat("mix.exs")
    end

    test "is for dev and test, and is not started" do
      assert with_options(~s({:debt_ceiling, "~> 0.1"})) =~
               ~s({:debt_ceiling, "~> 0.1", runtime: false, only: [:dev, :test]})

      assert with_options(~s({:debt_ceiling, path: "../dc"})) =~
               ~s({:debt_ceiling, path: "../dc", runtime: false, only: [:dev, :test]})
    end

    test "is for the environments of --only" do
      for argv <- [["--only", "dev"], ["--yes", "--only=dev"]] do
        assert with_options(~s({:debt_ceiling, "~> 0.1", only: [:dev]}), argv) =~
                 ~s({:debt_ceiling, "~> 0.1", only: [:dev], runtime: false})
      end
    end

    test "keeps the options the project's own has" do
      for {deps, options} <- [
            {[], [runtime: false, only: [:dev, :test]]},
            {[{:other, "~> 1.0", only: :dev}], [runtime: false, only: [:dev, :test]]},
            {[{:debt_ceiling, "~> 0.1"}], [runtime: false, only: [:dev, :test]]},
            {[{:debt_ceiling, "~> 0.1", only: :dev}], [runtime: false]},
            {[{:debt_ceiling, path: "../dc", only: [:dev, :test, :ci]}], [runtime: false]},
            {[{:debt_ceiling, "~> 0.1", only: :dev, runtime: false}], []}
          ] do
        assert Install.dep_opts([], deps, "") == options
      end
    end

    # With `--yes` Igniter replaces the project's own by `{:debt_ceiling, "~> 0.1"}` before it asks.
    test "gets back the environments it has in the committed mix.exs" do
      replaced = [{:debt_ceiling, "~> 0.1"}]

      for {only, envs} <- [
            {"only: :dev", [:dev]},
            {"only: [:dev, :test, :ci]", [:dev, :test, :ci]},
            {"override: true", [:dev, :test]}
          ] do
        committed = String.replace(mix_exs(""), "only: [:dev, :test]", only)
        assert Install.dep_opts([], replaced, committed) == [runtime: false, only: envs]
        assert Install.dep_opts(["--only", "dev"], replaced, committed) == [runtime: false]
      end
    end
  end

  # That it is when Igniter goes, as when Igniter's archive is done, only an install shows: the release's
  # tryout script (tryout-installer.sh) compiles the dependencies after one.
  test "is not compiled again while Igniter is there" do
    refute Install.__mix_recompile__?()
  end

  describe "a new project" do
    test "gets a config, the compiler and the tracer, and its baselines" do
      igniter = install()

      assert_creates(igniter, ".debt_ceiling.exs")
      assert_has_task(igniter, "debt_ceiling", [])

      mix = flat(igniter, "mix.exs")
      assert mix =~ "compilers: Mix.compilers() ++ #{@compilers}"
      assert mix =~ "elixirc_options: [ tracers: #{@tracers} ]"

      assert_has_notice(
        igniter,
        "Now commit mix.exs, mix.lock, .debt_ceiling/, .debt_ceiling.exs."
      )
    end

    test "gets a config that loads, with no debt in a new project's code" do
      text = content(install(), ".debt_ceiling.exs")
      assert {:ok, keyword} = Config.eval_string(text, ".debt_ceiling.exs")
      assert {:ok, config} = Config.from_keyword(keyword, "/nowhere")

      assert Enum.map(config.rules, &{&1.name, &1.tier}) == [
               debt_calls: :hard,
               config_reads: :reviewed,
               sleeps: :reviewed,
               runtime_atoms: :hard,
               io_inspects: :hard,
               dbg_calls: :hard,
               todos: :reviewed
             ]
    end

    test "gets rules that count what they are for" do
      %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, ".debt_ceiling.exs"), content(install(), ".debt_ceiling.exs"))

      File.write!(Path.join(dir, "lib/debt.ex"), """
      defmodule Debt do
        def config, do: Application.get_env(:debt, :url) || Application.fetch_env!(:debt, :uri)
        # TODO: remove
        def wait, do: Process.sleep(100)
        def atom(text), do: text |> String.to_atom() |> IO.inspect(label: "atom")
        def show(value), do: value |> dbg() |> then(&dbg(&1))
        def text(todo), do: "TODO: \#{todo}, see TODO" <> inspect(~w(FIXME))
      end
      """)

      File.write!(Path.join(dir, "lib/debt.html.heex"), """
      <p>TODO</p>
      <%!-- TODO: remove --%>
      <!-- FIXME -->
      """)

      # The rule on debt tags needs a Mix project: see below.
      rules = [:config_reads, :sleeps, :runtime_atoms, :io_inspects, :dbg_calls, :todos]
      assert {:ok, report} = Runner.run(dir, rules: rules)

      assert Map.new(report.outcomes, &{&1.rule, &1.total}) == %{
               config_reads: 2,
               sleeps: 1,
               runtime_atoms: 1,
               io_inspects: 1,
               dbg_calls: 2,
               todos: 3
             }
    end

    test "may read its config where Phoenix's generator does" do
      application = """
      defmodule Shop.Application do
        use Application

        def start(_type, _args) do
          children = [{DNSCluster, query: Application.get_env(:shop, :dns_cluster_query) || :ignore}]
          Supervisor.start_link(children, strategy: :one_for_one, name: Shop.Supervisor)
        end
      end
      """

      apps = umbrella(%{"shop" => app("Shop", ""), "back" => app("Back", "")})

      for {files, path} <- [
            {%{}, "lib/shop/application.ex"},
            {apps, "apps/shop/lib/shop/application.ex"}
          ] do
        %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})
        config = files |> Map.put(path, application) |> install() |> content(".debt_ceiling.exs")
        assert config =~ ~s(      allowed_in: ["#{path}"],\n)

        File.mkdir_p!(Path.dirname(Path.join(dir, path)))
        File.write!(Path.join(dir, path), application)
        File.write!(Path.join(dir, ".debt_ceiling.exs"), config)
        assert {:ok, %{outcomes: [%{total: 0}]}} = Runner.run(dir, rules: [:config_reads])
      end
    end

    test "without an application.ex is shown where to list the files that may read its config" do
      assert content(install(), ".debt_ceiling.exs") =~
               ~s(      # allowed_in: ["lib/my_app/application.ex"],\n)
    end

    test "is told how to check pull requests, and gets no workflow" do
      igniter = install()
      refute_creates(igniter, @workflow)
      assert_has_notice(igniter, &(&1 =~ "there is no .github directory (`--ci` writes one"))
    end

    test "is unchanged by a second run" do
      igniter = %{".github/dependabot.yml" => "version: 2\n"} |> install() |> apply_igniter!()
      again = Igniter.compose_task(igniter, "debt_ceiling.install", [])

      assert_unchanged(again)
      assert again.tasks == []
      assert again.warnings == []
      assert_has_notice(again, &(&1 =~ "Kept your .debt_ceiling.exs"))
      assert_has_notice(again, "Kept your #{@workflow}.")
      refute Enum.any?(again.notices, &(&1 =~ "commit"))
    end
  end

  describe "the rule on debt tags" do
    alias DebtCeiling.Test.MixProject

    @live "    debt_calls: [source: :debt_tags],\n"
    @off "    # debt_calls: [source: :debt_tags],\n"

    # A real project with the config the installer writes, whose first count is done.
    defp counted(config) do
      %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})

      MixProject.write(dir, %{
        "mix.exs" => MixProject.mix_exs(:shop),
        ".debt_ceiling.exs" => config,
        "lib/pricing.ex" => pricing(""),
        "lib/orders.ex" => orders("x")
      })

      assert {first, 0} = MixProject.mix(dir, ["debt_ceiling"])
      {dir, first}
    end

    defp pricing(tag) do
      """
      defmodule Shop.Pricing do
        #{tag}
        def round(a), do: a
      end
      """
    end

    defp orders(total) do
      """
      defmodule Shop.Orders do
        def total(x), do: #{total}
      end
      """
    end

    test "starts at zero, and compiles nothing in the next run" do
      {dir, first} = counted(content(install(), ".debt_ceiling.exs"))
      refute first =~ "compiling again"
      refute first =~ "debt:"
      assert first =~ ".debt_ceiling/debt_calls.txt (none -> 0)"

      for args <- [[], ["--check"]] do
        assert {output, 0} = MixProject.mix(dir, ["debt_ceiling" | args])
        assert output =~ "ok debt_calls: 0 (baseline 0)"
        refute output =~ "ompiling"
        refute output =~ "debt:"
        refute output =~ "note:"
      end
    end

    # The two examples in the config itself, taken out of their comments.
    test "counts from the first tag on, in the code or in debt_tags:" do
      config = content(install(), ".debt_ceiling.exs")
      assert [_, tag] = Regex.run(~r/^ +# +(@doc debt: .*)$/m, config)
      {dir, _first} = counted(config)

      MixProject.write(dir, %{"lib/pricing.ex" => pricing(tag)})
      assert {_output, 0} = MixProject.mix(dir, ["debt_ceiling"])
      MixProject.write(dir, %{"lib/orders.ex" => orders("Shop.Pricing.round(x)")})
      assert {output, 1} = MixProject.mix(dir, ["debt_ceiling", "--check"])
      assert output =~ "rose Shop.Pricing.round/1"

      assert [line, tags] = Regex.run(~r/^  # (debt_tags: .*,)$/m, config)
      dep = String.replace(tags, "{Jason, :decode!, 1}", "{Shop.Orders, :total, 1}")
      assert dep != tags
      {dir, _first} = counted(String.replace(config, line, "  " <> dep))

      MixProject.write(dir, %{
        "lib/basket.ex" =>
          "defmodule Shop.Basket do\n  def sum(x), do: Shop.Orders.total(x)\nend\n"
      })

      assert {output, 1} = MixProject.mix(dir, ["debt_ceiling", "--check"])
      assert output =~ "rose Shop.Orders.total/1"
    end

    test "is on when mix.exs has what it needs, before the installation or after it" do
      igniter = install()
      config = content(igniter, ".debt_ceiling.exs")
      assert config =~ @live
      refute config =~ @off
      refute Enum.any?(igniter.notices, &(&1 =~ "debt_calls"))

      wired = Map.take(apply_igniter!(igniter).assigns.test_files, ["mix.exs"])
      assert content(install(wired), ".debt_ceiling.exs") =~ @live
      assert content(install(umbrella(%{"a" => app("A", "")})), ".debt_ceiling.exs") =~ @live
    end

    # It would fail from the start, and with it every check.
    test "is commented out, with the reason, when it cannot work yet" do
      only_test = ~s([{:debt_ceiling, "~> 0.1", only: :test, runtime: false}])
      b = app("B", "")

      for {files, reason} <- [
            {%{"mix.exs" => mix_exs(",\n      elixirc_options: options()")},
             "mix.exs lacks the compiler and the tracer"},
            {umbrella(%{"a" => app("A", "", "[] ++ other()"), "b" => b}),
             "apps/a/mix.exs lacks the compiler and the tracer"},
            {umbrella(%{"a" => app("A", "")}, ", x: 1")
             |> Map.update!("mix.exs", &String.replace(&1, "deps: deps()", "deps: deps() ++ x()")),
             "no app's mix.exs has the compiler and the tracer"},
            {%{"mix.exs" => mix_exs(",\n      elixirc_options: [docs: false]")},
             "mix.exs has `docs: false`, and tags are read from the docs"},
            {umbrella(%{"a" => app("A", ",\n      elixirc_options: [docs: false]"), "b" => b}),
             "apps/a/mix.exs has `docs: false`, and tags are read from the docs"},
            {umbrella(%{"a" => app("A", "", only_test), "b" => b}),
             "apps/a/mix.exs has debt_ceiling in :test, but the check runs in :dev"}
          ] do
        igniter = install(files)
        config = content(igniter, ".debt_ceiling.exs")
        assert config =~ @off
        refute config =~ @live
        assert config =~ "    #   * #{reason}\n"

        assert {:ok, keyword} = Config.eval_string(config, ".debt_ceiling.exs")
        assert {:ok, %{rules: [%{name: :config_reads} | _]}} = Config.from_keyword(keyword, "/no")

        assert_has_notice(igniter, fn notice ->
          notice =~ "`debt_calls`" and notice =~ reason and
            notice =~ "Take the `#` off when this is solved."
        end)
      end
    end

    test "is commented out when docs: is computed, to turn on where docs are on" do
      computed = ",\n      elixirc_options: [docs: Mix.env() == :prod]"
      reason = "mix.exs computes `docs:`, and tags are read from the docs"
      ci = &String.replace(&1, "only: [:dev, :test]", "only: :ci")

      for {mix_exs, env} <- [{mix_exs(computed), ":dev"}, {ci.(mix_exs(computed)), ":ci"}] do
        igniter = install(%{"mix.exs" => mix_exs})
        config = content(igniter, ".debt_ceiling.exs")
        assert config =~ @off
        assert config =~ "    #   * #{reason}\n"

        assert config =~
                 "    # It may fail. Take the `#` off if docs are on in #{env}, where the check runs:\n"

        assert_has_notice(igniter, fn notice ->
          notice =~ "as it may fail: #{reason}. Take the `#` off if docs are on in #{env}, where"
        end)
      end
    end

    # What the other environments lack does not matter to it.
    test "is on in an umbrella whose apps have the dependency where the check runs" do
      only = &~s([{:debt_ceiling, "~> 0.1", only: #{&1}, runtime: false}])
      files = umbrella(%{"a" => app("A", "", only.(":dev")), "b" => app("B", "")})
      assert content(install(files), ".debt_ceiling.exs") =~ @live

      files =
        %{"a" => app("A", "", only.("[:test, :ci]"))}
        |> umbrella()
        |> Map.update!("mix.exs", &String.replace(&1, "[:dev, :test]", "[:test, :qa]"))

      assert content(install(files), ".debt_ceiling.exs") =~ @live
    end

    test "is not mentioned to a project that keeps its config" do
      igniter =
        install(%{
          ".debt_ceiling.exs" => "[rules: []]\n",
          "mix.exs" => mix_exs(",\n      elixirc_options: options()")
        })

      refute Enum.any?(igniter.notices, &(&1 =~ "debt_calls"))
    end
  end

  # The tests run in :test, so :ci stands for what the environment of the installation lacks.
  describe "a dependency that is not in :dev" do
    defp only(env, files \\ %{}, argv \\ []) do
      mix_exs = String.replace(mix_exs(""), "only: [:dev, :test]", "only: :#{env}")
      files |> Map.put("mix.exs", mix_exs) |> install(argv)
    end

    test "is counted in the environment it is in, by hand when Igniter runs in another" do
      igniter = only(:ci)
      assert igniter.tasks == []

      assert_has_notice(
        igniter,
        &(&1 =~ "Now run `MIX_ENV=ci mix debt_ceiling`, which writes today's counts")
      )

      assert_has_notice(igniter, &(&1 =~ "Then commit mix.exs, mix.lock, .debt_ceiling/"))
      refute Enum.any?(igniter.notices, &(&1 =~ "Now commit"))

      # As with MIX_ENV=test mix igniter.install.
      igniter = only(:dev)
      assert igniter.tasks == []
      assert_has_notice(igniter, &(&1 =~ "Now run `MIX_ENV=dev mix debt_ceiling`, which writes"))

      igniter = only(:test)
      assert_has_task(igniter, "debt_ceiling", [])
      refute Enum.any?(igniter.notices, &(&1 =~ "Now run"))
      assert_has_notice(igniter, &(&1 =~ "Now commit"))
    end

    test "has that environment in every command it is told" do
      for {igniter, prefix} <- [{only(:ci), "MIX_ENV=ci mix"}, {install(), "mix"}] do
        config = content(igniter, ".debt_ceiling.exs")
        assert config =~ ~r/^#     #{prefix} debt_ceiling +counts, /m

        assert config =~
                 ~r/^#     #{prefix} debt_ceiling\.update +accepts a rise, where a rule is `tier: :reviewed`$/m

        assert config =~ ~r/^#     #{prefix} debt_ceiling\.explain RULE +says /m

        assert_has_notice(igniter, fn notice ->
          notice =~ "run `#{prefix} debt_ceiling --check --base " and
            notice =~ "in the environment you run `mix debt_ceiling` in"
        end)
      end

      kept = only(:ci, %{".debt_ceiling.exs" => "[rules: []]\n"})
      assert_has_notice(kept, &(&1 =~ "`MIX_ENV=ci mix debt_ceiling` writes any baseline"))
    end
  end

  describe "an existing .debt_ceiling.exs" do
    test "is left alone, whatever is in it" do
      for text <- ["[rules: []]\n", "[ not elixir"] do
        igniter = install(%{".debt_ceiling.exs" => text})
        assert apply_igniter!(igniter).assigns.test_files[".debt_ceiling.exs"] == text
        assert igniter.tasks == []
        assert_has_notice(igniter, &(&1 =~ "Kept your .debt_ceiling.exs"))
      end
    end
  end

  describe "an existing mix.exs" do
    test "keeps its compilers, options and tracers" do
      mix =
        %{
          "mix.exs" =>
            mix_exs("""
            ,
                  compilers: [:boundary, :phoenix_live_view] ++ Mix.compilers(),
                  elixirc_options: [warnings_as_errors: true, tracers: [My.Tracer]]
            """)
        }
        |> install()
        |> flat("mix.exs")

      assert mix =~ "[:boundary, :phoenix_live_view] ++ Mix.compilers() ++ #{@compilers}"
      assert mix =~ "[ warnings_as_errors: true, tracers: [My.Tracer] ++ #{@tracers} ]"
    end

    test "uses the environments the dependency is installed in" do
      mix_exs = String.replace(mix_exs(""), "only: [:dev, :test]", "only: :test")

      igniter = install(%{"mix.exs" => mix_exs}, ["--ci"])
      assert flat(igniter, "mix.exs") =~ "if(Mix.env() in [:test], do: [:debt_ceiling], else: [])"
    end

    test "is left alone, with what to add, when its options are computed" do
      mix_exs = mix_exs(",\n      elixirc_options: options()", "  defp options, do: []")
      igniter = install(%{"mix.exs" => mix_exs})

      assert_unchanged(igniter, "mix.exs")

      assert_has_warning(igniter, fn warning ->
        warning =~
          "The :debt_ceiling compiler and the DebtCeiling.Tracer tracer were not added to mix.exs" and
          warning =~ "compilers: Mix.compilers() ++ #{@compilers}," and
          warning =~ "tracers: #{@tracers}"
      end)

      # The rest of the installation does not depend on it.
      assert_creates(igniter, ".debt_ceiling.exs")
    end

    test "gets the compiler and the tracer also when it compiles without docs" do
      igniter = install(%{"mix.exs" => mix_exs(",\n      elixirc_options: [docs: false]")})
      assert flat(igniter, "mix.exs") =~ "elixirc_options: [ docs: false, tracers: #{@tracers} ]"
      assert igniter.warnings == []
    end
  end

  describe "an umbrella" do
    test "gets one config, and each app the compiler, the tracer and the dependency" do
      files =
        umbrella(%{
          "a" => app("A", ""),
          "b" =>
            app(
              "B",
              ",\n      compilers: [:boundary] ++ Mix.compilers()",
              "[{:a, in_umbrella: true}]"
            )
        })

      igniter = install(files)

      assert_creates(igniter, ".debt_ceiling.exs")
      assert_unchanged(igniter, "mix.exs")

      for name <- ["a", "b"] do
        mix = flat(igniter, "apps/#{name}/mix.exs")
        assert mix =~ "Mix.compilers() ++ #{@compilers}"
        assert mix =~ "tracers: #{@tracers}"
        assert mix =~ ~s({:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false})
      end

      assert flat(igniter, "apps/b/mix.exs") =~ "[:boundary] ++ Mix.compilers()"
      assert flat(igniter, "apps/b/mix.exs") =~ "{:a, in_umbrella: true}"

      assert_has_notice(igniter, &(&1 =~ "apps/a/mix.exs, apps/b/mix.exs"))
      again = igniter |> apply_igniter!() |> Igniter.compose_task("debt_ceiling.install", [])
      assert_unchanged(again)
    end

    test "gives an app the path of a dependency by path" do
      files =
        %{"a" => app("A", "")}
        |> umbrella()
        |> Map.update!("mix.exs", &String.replace(&1, ~s("~> 0.1"), ~s(path: "../dc")))

      assert flat(install(files), "apps/a/mix.exs") =~ ~s({:debt_ceiling, path: "../../../dc",)
    end

    test "changes nothing in an app it cannot edit whole" do
      files = umbrella(%{"a" => app("A", "", "[] ++ other()"), "b" => app("B", "")})
      igniter = install(files)

      assert_unchanged(igniter, "apps/a/mix.exs")
      assert flat(igniter, "apps/b/mix.exs") =~ @compilers

      assert_has_warning(igniter, fn warning ->
        warning =~ "Nothing was added to apps/a/mix.exs" and
          warning =~ ~s({:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false})
      end)
    end

    test "uses each app's own environments for the dependency" do
      dep = ~s([{:debt_ceiling, "~> 0.1", only: :test, runtime: false}])
      igniter = install(umbrella(%{"a" => app("A", "", dep), "b" => app("B", "")}))
      assert flat(igniter, "apps/a/mix.exs") =~ "Mix.env() in [:test], do: [:debt_ceiling]"
      assert flat(igniter, "apps/b/mix.exs") =~ @compilers
    end

    test "has no app changed when the root does not say which dependency, or which apps" do
      apps = %{"a" => app("A", "")}

      for {from, to} <- [
            {"deps: deps()", "deps: deps() ++ more()"},
            {~s(apps_path: "apps"), "apps_path: apps()"}
          ] do
        files = apps |> umbrella() |> Map.update!("mix.exs", &String.replace(&1, from, to))
        igniter = install(files)
        assert_unchanged(igniter, "apps/a/mix.exs")
        assert_unchanged(igniter, "mix.exs")
        assert_has_warning(igniter, &(&1 =~ "No app's mix.exs was changed"))
      end
    end

    test "without apps gets the config" do
      igniter = install(umbrella(%{}))
      assert_creates(igniter, ".debt_ceiling.exs")
      assert_unchanged(igniter, "mix.exs")
    end

    test "is not installed from one of its apps" do
      igniter = install(%{"mix.exs" => app("A", "")})

      assert [issue] = igniter.issues
      assert issue =~ "Run `mix igniter.install debt_ceiling` at the umbrella's root"
      refute_creates(igniter, ".debt_ceiling.exs")
    end
  end

  describe "the workflow" do
    @github %{".github/dependabot.yml" => "version: 2\n"}

    test "is written to a project with a .github directory, or with --ci" do
      for {files, argv} <- [{@github, []}, {%{}, ["--ci"]}] do
        text = files |> install(argv) |> assert_creates(@workflow) |> content(@workflow)

        assert text =~
                 "on:\n  pull_request:\n  # Your default branch.\n  push:\n    branches: [main, master]\n"

        assert text =~ "merge_group:"
        assert text =~ "permissions:\n  contents: read\n"
        assert text =~ "fetch-depth: 0\n"
        refute text =~ "MIX_ENV:"
        assert text =~ "if you set MIX_ENV for that, set it here too."
        assert text =~ ~s(run: mix debt_ceiling --check --base "origin/$BASE"\n)
        assert text =~ "BASE: ${{ github.base_ref }}\n"

        assert text =~
                 "run: mix debt_ceiling --check\n        if: github.event_name != 'pull_request'\n"

        # Only the environment takes a value from the event, never a script.
        refute text =~ ~r/run:.*\$\{\{/
      end
    end

    test "uses the same checkout as this package's own" do
      used = &(~r/actions\/checkout@\S+/ |> Regex.scan(&1) |> Enum.uniq())
      workflow = %{} |> install(["--ci"]) |> content(@workflow)
      assert [_] = used.(workflow)
      assert used.(File.read!(".github/workflows/ci.yml")) == used.(workflow)
      assert used.(File.read!("guides/ci.md")) == used.(workflow)
    end

    test "is not written with --no-ci" do
      igniter = install(@github, ["--no-ci"])
      refute_creates(igniter, @workflow)
      refute Enum.any?(igniter.notices, &(&1 =~ "workflow"))
    end

    test "is left alone when there is one" do
      igniter = install(%{@workflow => "name: Mine\n"}, ["--ci"])
      assert_unchanged(igniter, @workflow)
      assert_has_notice(igniter, "Kept your #{@workflow}.")
    end

    test "uses the project's versions, of a version file or another workflow" do
      files = Map.put(@github, ".tool-versions", "erlang 27.2\nelixir 1.18.2-otp-27\n")
      text = files |> install() |> content(@workflow)
      assert text =~ ~s(# From .tool-versions.\n          elixir-version: "1.18"\n)
      assert text =~ ~s(otp-version: "27"\n)

      ci =
        "      - uses: erlef/setup-beam@v1\n        with:\n          elixir-version: '1.19.1'\n"

      files = %{".github/workflows/ci.yml" => ci <> "          otp-version: 28\n"}

      text =
        [files: files]
        |> test_project()
        # A test project's globs do not see directories with a dot; a real one's do.
        |> Igniter.include_existing_file(".github/workflows/ci.yml")
        |> Igniter.compose_task("debt_ceiling.install", [])
        |> content(@workflow)

      assert text =~ ~s(# From .github/workflows/ci.yml.\n          elixir-version: "1.19.1"\n)
      assert text =~ ~s(otp-version: "28"\n)
    end

    # The count is of what the environment compiles, so CI's has to be the one of a plain
    # `mix debt_ceiling`: Mix's own choice, `preferred_envs` included, wherever that has the dependency.
    test "sets no environment, unless the dependency is not in :dev" do
      for {only, env} <- [
            {"[:dev]", nil},
            {"[:test, :dev, :ci]", nil},
            {":test", "test"},
            {"[:ci, :test]", "test"},
            {"[:ci]", "ci"}
          ] do
        mix_exs = String.replace(mix_exs(""), "only: [:dev, :test]", "only: #{only}")
        text = %{"mix.exs" => mix_exs} |> install(["--ci"]) |> content(@workflow)

        if env,
          do:
            assert(
              text =~
                "use this one for `mix debt_ceiling` too.\n    env:\n      MIX_ENV: #{env}\n    steps:\n"
            ),
          else: refute(text =~ "MIX_ENV:")
      end
    end
  end
end
