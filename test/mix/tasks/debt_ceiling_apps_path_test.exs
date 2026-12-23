defmodule Mix.Tasks.DebtCeiling.AppsPathTest do
  # An umbrella whose apps are not in `apps/`: its rules read `<apps_path>/*/lib` unless `paths:` says
  # otherwise, rather than counting nothing in all of them.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.{Baseline, Test.GitRepo}

  setup {DebtCeiling.Test.TmpDir, :unique}

  @shared ~s(, build_path: "../../_build",) <>
            ~s( deps_path: "../../deps", lockfile: "../../mix.lock")

  @config """
  [
    rules: [
      debt_calls: [source: :debt_tags],
      naps: [source: :pattern, pattern: {:call, Process, :sleep}]
    ]
  ]
  """

  defp umbrella(dir, project) do
    write(dir, %{
      "mix.exs" => """
      defmodule Umbrella.MixProject do
        use Mix.Project
        def project, do: #{project}
        #{if project =~ "services()", do: ~s(defp services, do: "serv" <> "ices")}
      end
      """,
      ".debt_ceiling.exs" => @config,
      "services/core/mix.exs" => mix_exs(:core, @shared),
      "services/core/lib/core.ex" => """
      defmodule Core.Pricing do
        @doc debt: [reason: "v1"]
        def compute(a), do: a
      end
      """,
      "services/core/lib/caller.ex" => """
      defmodule Core.Caller do
        def run, do: [Core.Pricing.compute(1), Process.sleep(10)]
      end
      """
    })
  end

  defp run(dir, args) do
    {output, status} = mix(dir, args)
    {status, output}
  end

  defp rows(dir, rule) do
    {:ok, %Baseline{rows: rows}} = Baseline.read(dir, rule)
    rows
  end

  test "an apps_path of its own is read from mix.exs, and the calls in it counted", %{
    tmp_dir: dir
  } do
    umbrella(dir, ~s([apps_path: "services", version: "0.1.0", deps: []]))

    assert {0, _} = run(dir, ["debt_ceiling"])

    assert rows(dir, :debt_calls) == %{
             ["services/core/lib/core.ex", "(tag)", "Core.Pricing.compute/1"] => 0,
             ["services/core/lib/caller.ex", "Core.Caller.run/0", "Core.Pricing.compute/1"] => 1
           }

    assert rows(dir, :naps) == %{["services/core/lib/caller.ex"] => 1}

    # The compiler counts the same calls: none is new to it.
    assert {0, output} = run(dir, ["compile", "--force"])
    assert output =~ "1 known call site"
    refute output =~ "now calls"
  end

  test "an apps_path that Mix computes is known to the task, which runs in the project", %{
    tmp_dir: dir
  } do
    umbrella(dir, "[apps_path: services(), version: \"0.1.0\", deps: []]")

    assert {0, _} = run(dir, ["debt_ceiling"])
    assert rows(dir, :naps) == %{["services/core/lib/caller.ex"] => 1}
  end

  describe "on the base side, which has only the text of mix.exs" do
    setup %{tmp_dir: dir} do
      git = &GitRepo.git(dir, &1)
      git.(["init", "-q", "-b", "main"])
      git.(["config", "user.name", "T"])
      git.(["config", "user.email", "t@example.com"])
      git.(["config", "commit.gpgsign", "false"])
      %{git: git}
    end

    test "an apps_path of its own gives the base side its paths too", %{tmp_dir: dir, git: git} do
      umbrella(dir, ~s([apps_path: "services", version: "0.1.0", deps: []]))
      assert {0, _} = run(dir, ["debt_ceiling"])
      git.(["add", "-A"])
      git.(["commit", "-q", "-m", "main"])
      git.(["checkout", "-q", "-b", "feature"])

      write(dir, %{
        "services/core/lib/more.ex" => """
        defmodule Core.More do
          def nap, do: Process.sleep(1)
        end
        """
      })

      assert {1, output} = run(dir, ["debt_ceiling", "--check", "--base", "main"])
      assert output =~ "FAIL naps: 2 (baseline 1, base 1)"
    end

    test "a computed apps_path does not switch the compiler of an app off", %{tmp_dir: dir} do
      umbrella(dir, "[apps_path: services(), version: \"0.1.0\", deps: []]")
      assert {0, _} = run(dir, ["debt_ceiling"])

      # The compile runs in the app, whose parent directory is the umbrella's apps directory.
      assert {0, output} = run(dir, ["compile", "--force"])
      refute output =~ "something other than a string"
      assert output =~ "1 known call site"
    end

    test "a computed apps_path on the base side is a notice, not zero files", %{
      tmp_dir: dir,
      git: git
    } do
      umbrella(dir, "[apps_path: services(), version: \"0.1.0\", deps: []]")
      assert {0, _} = run(dir, ["debt_ceiling"])
      git.(["add", "-A"])
      git.(["commit", "-q", "-m", "main"])
      git.(["checkout", "-q", "-b", "feature"])
      write(dir, %{"README.md" => "x"})
      git.(["add", "-A"])
      git.(["commit", "-q", "-m", "feature"])

      assert {0, output} = run(dir, ["debt_ceiling", "--check", "--base", "main"])
      assert output =~ "could not read the base branch's .debt_ceiling.exs"
      assert output =~ "mix.exs sets apps_path: to something other than a string"
    end
  end
end
