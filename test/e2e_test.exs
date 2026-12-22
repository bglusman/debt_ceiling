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
end
