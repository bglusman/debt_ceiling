defmodule DebtCeiling.Install.MixExsTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Install.MixExs

  @compilers "if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: [])"
  @tracers "if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])"

  defp file(project, functions \\ "") do
    """
    defmodule App.MixProject do
      use Mix.Project

      def project do
        #{project}
      end
      #{functions}
    end
    """
  end

  defp wire(text, opts \\ []),
    do: MixExs.wire(text, Keyword.merge([envs: [:dev, :test], dep: nil], opts))

  # The project a wired `mix.exs` gives in an environment: what counts is what Mix reads.
  defp project(text, env) do
    module = "App#{System.unique_integer([:positive])}"

    text =
      text
      |> String.replace("App.MixProject", module)
      |> String.replace("use Mix.Project", "")
      |> String.replace("Mix.env()", inspect(env))

    [{module, _} | _] = Code.compile_string(text)
    module.project()
  end

  defp wired(project, functions \\ "") do
    assert {:ok, text} = wire(file(project, functions))
    assert {:ok, ^text} = wire(text), "a second run changed:\n#{text}"
    dev = project(text, :dev)
    prod = project(text, :prod)
    {dev[:compilers], dev[:elixirc_options], prod[:compilers], prod[:elixirc_options]}
  end

  @mix Mix.compilers()
  @ours [:debt_ceiling]
  @tracer DebtCeiling.Tracer

  test "adds what is missing, for the dependency's environments only" do
    added = {@mix ++ @ours, [tracers: [@tracer]], @mix, [tracers: []]}

    for project <- [
          "[app: :app]",
          "[app: :app,]",
          "[\n  app: :app, # the, app]\n  # {:commented, out},\n]",
          ~s([app: :app, description: "Ünï, cödé"]),
          "version = \"1\"\n[app: :app, version: version]",
          "[]"
        ] do
      assert wired(project) == added, project
    end

    assert {:ok, text} =
             wire("defmodule A do\n  use Mix.Project\n  def project, do: [app: :a]\nend")

    assert text =~ @compilers
  end

  test "keeps the compilers there are, however they are written" do
    last = ["[app: :app, compilers: ", "]"]
    first = ["[compilers: ", ", # a, comment\n app: :app]"]

    for {compilers, value, places} <- [
          {"[:boundary] ++ Mix.compilers()", [:boundary | @mix], [first, last]},
          {"[:elixir, :app]", [:elixir, :app], [first, last]},
          {"[:elixir, :app,]", [:elixir, :app], [first, last]},
          {"Mix.compilers() -- [:app]", @mix -- [:app], [first, last]},
          {"Mix.compilers() |> Enum.reverse()", Enum.reverse(@mix), [first, last]},
          {"(if true do\n [:elixir] # why, not\n end)", [:elixir], [first, last]},
          {"extra(:x)", [:x], [first, last]},
          {"@extra", [:y], [first, last]},
          {"if(true, do: [:elixir], else: [])", [:elixir], [first, last]},
          # Without parentheses a call is only valid at the end.
          {"extra :x", [:x], [last]}
        ],
        [before, rest] <- places do
      # An attribute is read where it is used, so it has to come first.
      text =
        (before <> compilers <> rest)
        |> file("def extra(x), do: [x | tl(@extra)]")
        |> String.replace("use Mix.Project", "use Mix.Project\n  @extra [:y]")

      assert {:ok, new} = wire(text), text
      assert {:ok, ^new} = wire(new)
      assert project(new, :dev)[:compilers] == value ++ @ours, new
      assert project(new, :prod)[:compilers] == value, new
      assert project(new, :dev)[:app] == :app
    end
  end

  test "keeps the options and tracers there are" do
    for {options, dev, prod} <- [
          {"[]", [tracers: [@tracer]], [tracers: []]},
          {"[warnings_as_errors: true]", [warnings_as_errors: true, tracers: [@tracer]],
           [warnings_as_errors: true, tracers: []]},
          {"[tracers: [Enum], debug_info: true]", [tracers: [Enum, @tracer], debug_info: true],
           [tracers: [Enum], debug_info: true]},
          {"[tracers: List.wrap(Enum)]", [tracers: [Enum, @tracer]], [tracers: [Enum]]},
          {"[docs: false]", [docs: false, tracers: [@tracer]], [docs: false, tracers: []]}
        ] do
      assert {_, ^dev, _, ^prod} = wired("[app: :app, elixirc_options: #{options}]")
    end
  end

  test "leaves what is there already, also in a function or attribute of the project" do
    for text <- [
          file(
            "[compilers: Mix.compilers() ++ [:debt_ceiling], elixirc_options: [tracers: [DebtCeiling.Tracer]]]"
          ),
          file(
            "[compilers: compilers(Mix.env()), elixirc_options: options()]",
            """
            defp compilers(env) when env in [:dev, :test], do: Mix.compilers() ++ ours()
            defp compilers(_), do: Mix.compilers()
            defp ours, do: [:debt_ceiling]
            defp options, do: if(Mix.env() == :dev, do: @options, else: [])
            @options [tracers: [DebtCeiling.Tracer]]
            """
          )
        ] do
      assert wire(text) == {:ok, text}
    end
  end

  test "changes nothing, and says what to add, when a value is not written where it is used" do
    for {project, functions} <- [
          {"[elixirc_options: options()]", "defp options, do: []"},
          {"[elixirc_options: [docs: true] ++ options()]", "defp options, do: []"},
          {"[elixirc_options: [{:tracers, []}]]", ""},
          {"[elixirc_options: [tracers: nil]]", ""},
          {"[compilers: nil]", ""},
          {"[compilers: [], compilers: []]", ""},
          {"[{:compilers, []}]", ""},
          {"[app: :app] ++ shared()", "defp shared, do: []"},
          {"Keyword.merge([app: :app], [])", ""},
          {"shared()", "defp shared, do: [app: :app]"},
          {"[{:app, :app} | shared()]", "defp shared, do: []"}
        ] do
      assert {:manual, snippet} = wire(file(project, functions)), project
      assert snippet =~ "compilers: Mix.compilers() ++ #{@compilers},"
      assert snippet =~ "tracers: #{@tracers}"
      refute snippet =~ "deps/0"
    end

    for text <- ["", "defmodule A do", "defmodule A do\nend", "use Mix.Project", ":ok"] do
      assert {:manual, _} = wire(text), text
    end
  end

  describe "the dependency" do
    @dep ~s({:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false})

    test "is read with its environments" do
      for {dep, envs} <- [
            {@dep, [:dev, :test]},
            {~s({:debt_ceiling, "~> 0.1"}), [:dev, :test]},
            {~s({:debt_ceiling, "~> 0.1", only: :dev}), [:dev]},
            {~s({:debt_ceiling, "~> 0.1", [only: [:test, :ci]]}), [:test, :ci]},
            {~s|{:debt_ceiling, github: "bglusman/debt_ceiling", only: envs()}|, [:dev, :test]},
            {~s({:debt_ceiling, path: "../dc", only: []}), [:dev, :test]}
          ],
          text <- [
            file("[deps: [#{dep}]]"),
            file("[deps: deps()]", "defp deps, do: [{:a, \"~> 1.0\"}, #{dep}]"),
            file("[deps: deps()]", "defp deps do\n x = 1\n [#{dep}, {:a, \"~> 1.0\"}]\n end")
          ] do
        assert MixExs.dep(text) == {:ok, %{source: dep, envs: envs}}
      end
    end

    test "is not found when it is not there, or not written out" do
      for text <- [
            file("[app: :debt_ceiling]"),
            file("[deps: []]"),
            file("[deps: deps()]", "defp deps, do: [{:a, []}] ++ more()"),
            file("[deps: deps(:all)]", "defp deps(_), do: [#{@dep}]"),
            "defmodule A do"
          ] do
        assert MixExs.dep(text) == :none
      end
    end

    test "keeps its directory when it goes to an app's mix.exs" do
      dep = &"{:debt_ceiling, path: #{inspect(&1)}, only: :dev}"

      for {path, deeper} <- [{"../dc", "../../../dc"}, {"dc", "../../dc"}, {"/x/dc", "/x/dc"}] do
        assert {:ok, %{source: source}} = MixExs.dep(file("[deps: [#{dep.(path)}]]"), up: 2)
        assert source == dep.(deeper)
      end
    end

    test "is added to an app's when it is missing" do
      for {project, functions} <- [
            {"[deps: deps()]", "defp deps, do: []"},
            {"[deps: deps()]", "defp deps do\n [\n {:a, \"~> 1.0\"} # b\n ]\n end"},
            {"[deps: []]", ""},
            {"[app: :app]", ""}
          ] do
        assert {:ok, text} = wire(file(project, functions), dep: @dep)
        assert {:ok, %{source: @dep}} = MixExs.dep(text)
        assert {:ok, ^text} = wire(text, dep: @dep)
      end
    end

    test "changes nothing when it cannot be added: the tracer would break the compile" do
      text = file("[deps: deps()]", "defp deps, do: [] ++ more()")
      assert {:manual, snippet} = wire(text, dep: @dep)

      assert snippet == """
                 # in project/0
                 compilers: Mix.compilers() ++ #{@compilers},
                 elixirc_options: [
                   tracers: #{@tracers}
                 ]

                 # in deps/0
                 #{@dep}
             """
    end
  end

  test "knows whether a project compiles with docs" do
    for {project, functions, docs} <- [
          {"[elixirc_options: [docs: false]]", "", false},
          {"[elixirc_options: options()]", "defp options, do: [docs: false]", false},
          {"[elixirc_options: [docs: Mix.env() == :prod]]", "", :computed},
          {"[elixirc_options: @options]", "@options [docs: docs?()]", :computed},
          {"[elixirc_options: [docs: true]]", "", true},
          {"[elixirc_options: [debug_info: false]]", "", true},
          {"[elixirc_options: options()]", "defp options, do: []", true},
          {"[app: :app, docs: [main: \"readme\"]]", "", true}
        ] do
      assert {project, MixExs.docs(file(project, functions))} == {project, docs}
    end

    assert MixExs.docs("not elixir (") == true
  end

  test "knows an umbrella and its apps" do
    assert MixExs.apps_path(file(~s([apps_path: "apps"]))) == {:ok, "apps"}
    assert MixExs.apps_path(file("[apps_path: path()]")) == :unknown
    assert MixExs.apps_path(file("[app: :app]")) == :none
    assert MixExs.apps_path("not elixir (") == :none

    assert MixExs.umbrella_app?(file(~s([lockfile: "../../mix.lock"])))
    refute MixExs.umbrella_app?(file(~s([lockfile: "mix.lock"])))
    refute MixExs.umbrella_app?(file("[app: :app]"))
  end
end
