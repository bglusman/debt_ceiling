defmodule DebtCeiling.E2ETest do
  # Runs the Mix tasks in-process against throwaway git repos. It changes the cwd, so it is not async.
  use ExUnit.Case, async: false

  alias DebtCeiling.Test.GitRepo

  @moduletag :e2e

  setup do
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    cwd = File.cwd!()
    repo = GitRepo.new()
    File.cd!(repo)

    on_exit(fn ->
      File.cd!(cwd)
      Mix.shell(previous_shell)
      GitRepo.cleanup(repo)
    end)

    GitRepo.write(repo, ".debt_ceiling.exs", """
    [
      rules: [
        config_reads: [
          source: DebtCeiling.Sources.Pattern,
          pattern: {:call, Application, :get_env},
          message: "Read config through the Settings module."
        ],
        todo: [source: DebtCeiling.Sources.Regex, regex: ~r/TODO/, glob: "**/*.ex"]
      ]
    ]
    """)

    GitRepo.write(repo, "lib/a.ex", module("A", reads: 3, todos: 2))
    %{repo: repo}
  end

  defp module(name, reads: reads, todos: todos) do
    calls = for i <- 1..reads//1, do: "  def r#{i}, do: Application.get_env(:app, :k#{i})\n"
    notes = for i <- 1..todos//1, do: "  # TODO item #{i}\n"
    "defmodule #{name} do\n#{calls}#{notes}end\n"
  end

  defp run(task, args) do
    flush()

    result =
      try do
        Mix.Task.rerun(task, args)
        0
      catch
        :exit, {:shutdown, status} -> status
      end

    {result, flush() |> Enum.join("\n")}
  end

  defp flush(acc \\ []) do
    receive do
      {:mix_shell, kind, [message]} when kind in [:info, :error] ->
        flush([IO.iodata_to_binary(message) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp baseline(repo, rule), do: File.read!(Path.join(repo, ".debt_ceiling/#{rule}.txt"))

  test "seed, rise caught against the base, fall kept, and a merge ref with no false rise", %{
    repo: repo
  } do
    # 1. The first run seeds both baselines.
    assert {0, out} = run("debt_ceiling", [])
    assert out =~ "Updated .debt_ceiling/config_reads.txt (none -> 3). Commit this change."
    assert out =~ "Updated .debt_ceiling/todo.txt (none -> 2). Commit this change."
    assert baseline(repo, "config_reads") =~ "lib/a.ex\t3"
    GitRepo.commit(repo, "seed")

    assert {0, _} = run("debt_ceiling", ["--check"])

    # 2. A branch that adds a call without raising the baseline fails against main.
    GitRepo.branch(repo, "feature")
    GitRepo.write(repo, "lib/a.ex", module("A", reads: 4, todos: 2))
    GitRepo.commit(repo, "add a call")

    assert {1, out} = run("debt_ceiling", ["--check", "--base", "main"])
    assert out =~ "FAIL config_reads"
    assert out =~ "lib/a.ex"

    # 3. Removing two calls lowers the baseline on the next local run; it then passes in CI.
    GitRepo.write(repo, "lib/a.ex", module("A", reads: 2, todos: 2))
    assert {0, out} = run("debt_ceiling", [])
    assert out =~ "Updated .debt_ceiling/config_reads.txt (3 -> 2). Commit this change."
    assert baseline(repo, "config_reads") =~ "lib/a.ex\t2"

    GitRepo.commit(repo, "pay down")

    assert {0, out} = run("debt_ceiling", ["--check", "--base", "main"])
    refute out =~ "FAIL"
  end

  test "a merge ref after main paid debt down shows no false rise", %{repo: repo} do
    GitRepo.write(repo, "lib/b.ex", module("B", reads: 2, todos: 0))
    assert {0, _} = run("debt_ceiling", [])
    GitRepo.commit(repo, "seed")

    GitRepo.branch(repo, "feature")
    GitRepo.write(repo, "lib/c.ex", module("C", reads: 0, todos: 0))
    GitRepo.commit(repo, "feature work")

    GitRepo.checkout(repo, "main")
    GitRepo.write(repo, "lib/b.ex", module("B", reads: 1, todos: 0))
    assert {0, out} = run("debt_ceiling", [])
    assert out =~ "Updated .debt_ceiling/config_reads.txt (5 -> 4). Commit this change."
    tip = GitRepo.commit(repo, "main pays debt down")

    GitRepo.git(repo, ["checkout", "-q", "--detach", "main"])
    GitRepo.merge_no_ff(repo, "feature")

    assert {0, out} = run("debt_ceiling", ["--check", "--base", "main"])
    refute out =~ "FAIL"
    assert out =~ "config_reads: 4 (baseline 4, base 4)"

    assert {0, _} =
             run("debt_ceiling.report", [
               "--format",
               "json",
               "--out",
               "report.json",
               "--base",
               "main"
             ])

    assert %{"base" => %{"commit" => ^tip, "mode" => "merge_ref"}} =
             repo |> Path.join("report.json") |> File.read!() |> Jason.decode!()
  end

  # What the CHANGELOG tells a project to do when alpha.2 counts more than alpha.1 did.
  test "an upgrade whose counts moved lands with an allow_rise that the next pull request removes",
       %{
         repo: repo
       } do
    # The baseline alpha.1 wrote: it did not count the `apply/3` that the code has.
    GitRepo.write(repo, "lib/a.ex", module("A", reads: 1, todos: 0))
    assert {0, _} = run("debt_ceiling", [])
    code = module("A", reads: 1, todos: 0)
    apply_call = "  def r2, do: apply(Application, :get_env, [:app, :k2])\n"
    GitRepo.write(repo, "lib/a.ex", String.replace(code, "end\n", apply_call <> "end\n"))
    GitRepo.commit(repo, "alpha.1")
    GitRepo.branch(repo, "upgrade")

    # The upgrade changes no code, and CI fails it: the count moved.
    assert {0, out} = run("debt_ceiling.update", [])
    assert out =~ "Updated .debt_ceiling/config_reads.txt (1 -> 2)."
    GitRepo.commit(repo, "update the baselines")
    assert {1, out} = run("debt_ceiling", ["--check", "--base", "main"])
    assert out =~ "FAIL config_reads: 2 (baseline 2, base 1)"

    # An allowance for the new total lets it through as a review.
    config = File.read!(Path.join(repo, ".debt_ceiling.exs"))

    GitRepo.write(
      repo,
      ".debt_ceiling.exs",
      String.replace(
        config,
        ~s(message: "Read config through the Settings module."),
        ~s(message: "Read config through the Settings module.",\n      allow_rise: [to: 2, reason: "alpha.2 counts apply/3"]\n)
      )
    )

    GitRepo.commit(repo, "allow the recount")
    assert {0, out} = run("debt_ceiling", ["--check", "--base", "main"])
    assert out =~ "REVIEW config_reads: 2 (baseline 2, base 1)"
    assert out =~ "Rules that now allow a rise (allow_rise: is new or higher): config_reads"

    # Merged, the next pull request takes it out, and passes without it.
    GitRepo.checkout(repo, "main")
    GitRepo.merge_no_ff(repo, "upgrade")
    GitRepo.branch(repo, "next")
    GitRepo.write(repo, ".debt_ceiling.exs", config)
    GitRepo.commit(repo, "remove the allowance")
    assert {0, out} = run("debt_ceiling", ["--check", "--base", "main"])
    assert out =~ "ok config_reads: 2 (baseline 2, base 2)"
  end
end
