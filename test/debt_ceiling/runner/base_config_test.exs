defmodule DebtCeiling.Runner.BaseConfigTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # Reading the base branch's `.debt_ceiling.exs`, which is somebody else's code.

  import ExUnit.CaptureIO

  alias DebtCeiling.Outcome
  alias DebtCeiling.Test.{GitRepo, StubSource}

  defmodule Probe do
    @moduledoc false
    def v, do: :head
  end

  describe "the base side" do
    test "a base config that defines a module is not evaluated", %{repo: repo} do
      probe = "DebtCeiling.Runner.BaseConfigTest.Probe"
      body = "quote(do: def(v, do: :base))"

      definitions = [
        "defmodule #{probe} do\n  def v, do: :base\nend",
        "if true do\n  defmodule #{probe} do\n    def v, do: :base\n  end\nend",
        "Kernel.defmodule #{probe} do\n  def v, do: :base\nend",
        "Elixir.Kernel.defmodule(#{probe}, do: def(v, do: :base))",
        ":\"Elixir.Kernel\".defmodule(#{probe}, do: def(v, do: :base))",
        "Module.create(#{probe}, #{body}, __ENV__)",
        "Elixir.Module.create(#{probe}, #{body}, __ENV__)",
        ":\"Elixir.Module\".create(#{probe}, #{body}, __ENV__)"
      ]

      for {definition, n} <- Enum.with_index(definitions) do
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "base-#{n}"])

        GitRepo.write(
          repo,
          ".debt_ceiling.exs",
          definition <> "\n[rules: [debt: [source: DebtCeiling.Test.StubSource]]]\n"
        )

        baseline(repo, :debt, %{"lib/a.ex" => 1})
        GitRepo.commit(repo, "base defines a module")
        GitRepo.branch(repo, "feature-#{n}")
        config(repo, debt: [])
        stub(repo, %{debt: %{"lib/a.ex" => 2}})
        baseline(repo, :debt, %{"lib/a.ex" => 2})
        GitRepo.commit(repo, "raise")

        report = run!(repo, mode: :check, base: "base-#{n}")

        assert DebtCeiling.Runner.BaseConfigTest.Probe.v() == :head, "evaluated: #{definition}"

        assert report.notes == [
                 "could not read the base branch's .debt_ceiling.exs: it defines a module, " <>
                   "which would replace this checkout's code, so it is not evaluated; " <>
                   "rule changes cannot be listed"
               ]

        assert report.lifecycle == %{
                 new_rules: [],
                 removed_rules: [],
                 changed_rules: [],
                 missing_base_baselines: [],
                 changed_settings: [],
                 raised_allowances: []
               }

        assert %Outcome{status: :fail, base_total: 1} = outcome(report, :debt)
      end
    end

    test "a base config that does not parse is a note naming the syntax error", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", "[rules: [")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {report, stderr} = with_io(:stderr, fn -> run!(repo, mode: :check, base: "main") end)

      assert stderr == ""
      assert [note] = report.notes
      assert note =~ "could not read the base branch's .debt_ceiling.exs: "
      assert note =~ ".debt_ceiling.exs (base)"
      assert note =~ "; rule changes cannot be listed"
    end

    test "the base side's default paths come from the base commit's apps", %{repo: repo} do
      config(repo, inherits: [], own: [paths: ["src"]])
      GitRepo.write(repo, "apps/a/lib/a.ex", "a\n")
      GitRepo.write(repo, "apps/docs/README", "no lib here\n")
      GitRepo.commit(repo, "main with one app")
      GitRepo.branch(repo, "feature")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == []

      GitRepo.write(repo, "apps/b/lib/b.ex", "b\n")
      GitRepo.commit(repo, "add an app")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits]
    end

    test "the base side's apps come from the apps_path in its mix.exs", %{repo: repo} do
      config(repo, inherits: [], own: [paths: ["src"]])

      GitRepo.write(
        repo,
        "mix.exs",
        ~s(defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: "services"]\nend\n)
      )

      GitRepo.write(repo, "services/a/lib/a.ex", "a\n")
      GitRepo.write(repo, "apps/z/lib/z.ex", "not the apps\n")
      GitRepo.commit(repo, "main with a services umbrella")
      GitRepo.branch(repo, "feature")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == []

      GitRepo.write(repo, "services/b/lib/b.ex", "b\n")
      GitRepo.commit(repo, "add an app")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits]
    end

    @plain "defmodule M do\n  use Mix.Project\n  def project, do: [app: :m]\nend\n"
    @umbrella "defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: \"apps\"]\nend\n"

    test "a plain project's apps/ is not read as an umbrella's, on either side", %{repo: repo} do
      config(repo, inherits: [])
      GitRepo.write(repo, "mix.exs", @plain)
      GitRepo.write(repo, "lib/a.ex", "a\n")
      GitRepo.write(repo, "apps/ui/lib/ui.ex", "ui\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "apps/ui2/lib/ui2.ex", "ui\n")
      GitRepo.commit(repo, "another directory in apps")

      assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == []
    end

    for {name, from, to} <- [
          {"into an umbrella", :plain, :umbrella},
          {"back into a plain project", :umbrella, :plain}
        ] do
      test "a PR that turns a project #{name} changes the rule, hiding nothing", %{repo: repo} do
        mix_exs = %{plain: @plain, umbrella: @umbrella}
        config(repo, inherits: [])
        GitRepo.write(repo, "mix.exs", mix_exs[unquote(from)])
        GitRepo.write(repo, "lib/a.ex", "a\n")
        GitRepo.write(repo, "apps/ui/lib/ui.ex", "ui\n")
        GitRepo.commit(repo, "main")
        GitRepo.branch(repo, "feature")
        GitRepo.write(repo, "mix.exs", mix_exs[unquote(to)])
        GitRepo.commit(repo, "the PR")

        # The paths were lib and are apps/ui/lib, or the other way: said, not hidden.
        assert run!(repo, mode: :check, base: "main").lifecycle.changed_rules == [:inherits]
      end
    end

    test "a base mix.exs that is not Elixir is said, not read as no apps", %{repo: repo} do
      config(repo, inherits: [])
      GitRepo.write(repo, "mix.exs", "defmodule M do\n  def project, do: [\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      GitRepo.write(repo, "mix.exs", @plain)
      GitRepo.write(repo, "lib/a.ex", "a\n")
      GitRepo.commit(repo, "feature")

      assert [note] = run!(repo, mode: :check, base: "main").notes
      assert note =~ "mix.exs cannot be read"
    end

    test "a computed apps_path on the base side is said, not read as no apps", %{repo: repo} do
      config(repo, inherits: [])

      GitRepo.write(
        repo,
        "mix.exs",
        "defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: dir()]\nend\n"
      )

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")

      GitRepo.write(
        repo,
        "mix.exs",
        ~s(defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: "apps"]\nend\n)
      )

      GitRepo.commit(repo, "feature")

      report = run!(repo, mode: :check, base: "main")
      assert [note] = report.notes
      assert note =~ "could not read the base branch's .debt_ceiling.exs"
      assert note =~ "mix.exs sets apps_path: to something other than a string"
    end

    test "a project in a subdirectory of its repository reads its own base side", %{repo: repo} do
      project = Path.join(repo, "sub")
      # The repository's top level has its own project, which must not be read.
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 9})
      GitRepo.write(repo, "apps/top/lib/t.ex", "t\n")
      config(project, inherits: [], debt: [paths: ["lib"]])
      baseline(project, :debt, %{"lib/a.ex" => 1})
      GitRepo.write(project, "lib/a.ex", "a\n")
      GitRepo.write(project, "apps/a/lib/a.ex", "a\n")
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")

      unchanged = run!(project, mode: :check, base: "main")
      assert unchanged.lifecycle.changed_rules == []
      assert unchanged.notes == []

      stub(project, %{debt: %{"lib/a.ex" => 2}})
      baseline(project, :debt, %{"lib/a.ex" => 2})
      GitRepo.write(project, "apps/b/lib/b.ex", "b\n")
      GitRepo.commit(repo, "raise and add an app")

      report = run!(project, mode: :check, base: "main")

      assert %Outcome{status: :fail, base_total: 1, total: 2} = outcome(report, :debt)
      assert report.lifecycle.changed_rules == [:inherits]
    end

    test "evaluating the base config prints nothing", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", """
      IO.puts("hello from the base config")
      IO.warn("a warning from the base config")
      _ = fn unused -> :ok end
      [rules: [debt: [source: DebtCeiling.Test.StubSource]]]
      """)

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {{report, stdout}, stderr} =
        with_io(:stderr, fn -> with_io(fn -> run!(repo, mode: :check, base: "main") end) end)

      assert stdout == ""
      assert stderr == ""
      assert report.notes == []
      assert report.lifecycle.changed_rules == []
    end

    test "a failing base config's note carries the diagnostics it emitted", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", """
      IO.puts("hello from the base config")
      _ = fn unused -> :ok end
      raise "broken"
      """)

      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [])
      GitRepo.commit(repo, "feature")

      {{report, stdout}, stderr} =
        with_io(:stderr, fn -> with_io(fn -> run!(repo, mode: :check, base: "main") end) end)

      assert stdout == ""
      assert stderr == ""
      assert [note] = report.notes
      assert note =~ "failed to load: broken"
      assert note =~ ~s(variable "unused" is unused)
      assert note =~ "; rule changes cannot be listed"
    end

    test "a base config with a syntax error or a non-keyword value makes every rule new",
         %{repo: repo} do
      for text <- ["[rules: [", ":not_a_list"] do
        GitRepo.git(repo, ["checkout", "-q", "--orphan", "main-#{:erlang.phash2(text)}"])
        GitRepo.git(repo, ["rm", "-rfq", "--ignore-unmatch", "."])
        GitRepo.write(repo, ".debt_ceiling.exs", text)
        GitRepo.commit(repo, "base")
        base = "main-#{:erlang.phash2(text)}"
        GitRepo.branch(repo, "feature-#{:erlang.phash2(text)}")
        config(repo, debt: [])
        GitRepo.commit(repo, "feature")

        {report, stderr} = with_io(:stderr, fn -> run!(repo, mode: :check, base: base) end)
        assert stderr == ""
        assert [note] = report.notes
        assert note =~ "could not read the base branch's .debt_ceiling.exs: "
        assert report.lifecycle.new_rules == [:debt]
      end
    end

    test "base rules whose source module is gone are still listed as removed or changed",
         %{repo: repo} do
      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          rules: [
            debt: [source: StubSource],
            plugin: [source: Gone.Plugin.Source, policy: :ceiling],
            replaced: [source: Gone.Plugin.Source, policy: :ceiling],
            disabled: false
          ]
        )
      )

      baseline(repo, :debt, %{"lib/a.ex" => 1})
      baseline(repo, :replaced, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}, replaced: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, debt: [], replaced: [])
      GitRepo.commit(repo, "drop the plugin")

      report = run!(repo, mode: :check, base: "main")

      assert report.notes == []

      assert report.lifecycle == %{
               new_rules: [],
               removed_rules: [:plugin],
               changed_rules: [:replaced],
               missing_base_baselines: [],
               changed_settings: [],
               raised_allowances: []
             }

      assert %Outcome{base_total: 1} = outcome(report, :debt)
      assert %Outcome{base_total: 1} = outcome(report, :replaced)
    end
  end

  describe "a pattern rule that was weakened" do
    @get_env "{:call, Application, [:get_env, :fetch_env]}"
    @own_key "{:match, quote(do: Application.get_env(_, __MODULE__))}"
    @other_key "{:match, quote(do: Application.get_env(_, :other))}"
    @both "[#{@get_env}, {:call, System, :get_env}]"

    defp pattern_config(repo, {pattern, except}) do
      except = if except, do: ", except: #{except}", else: ""

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        "[rules: [reads: [pattern: #{pattern}#{except}]]]\n"
      )
    end

    # The rules the feature branch changed when it moves from one definition of `reads` to another.
    defp changed_rules(repo, from, to) do
      GitRepo.write(repo, "lib/a.ex", "defmodule A do\nend\n")
      baseline(repo, :reads, %{})
      pattern_config(repo, from)
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      pattern_config(repo, to)
      GitRepo.write(repo, "lib/b.ex", "defmodule B do\nend\n")
      GitRepo.commit(repo, "feature")
      run!(repo, mode: :check, base: "main").lifecycle.changed_rules
    end

    test "the same definition is not a change", %{repo: repo} do
      assert changed_rules(repo, {@get_env, @own_key}, {@get_env, @own_key}) == []
    end

    for {name, from, to} <- [
          {"an except: added", {@get_env, nil}, {@get_env, @own_key}},
          {"an except: widened", {@get_env, @own_key},
           {@get_env, "[#{@own_key}, #{@other_key}]"}},
          {"an except: that lost a member", {@get_env, "[#{@own_key}, #{@other_key}]"},
           {@get_env, @own_key}},
          {"a pattern that lost a list member", {@both, nil}, {"[#{@get_env}]", nil}},
          {"a pattern that gained a list member", {"[#{@get_env}]", nil}, {@both, nil}}
        ] do
      test "#{name} is a changed rule", %{repo: repo} do
        assert changed_rules(repo, unquote(from), unquote(to)) == [:reads]
      end
    end
  end
end
