defmodule Mix.Tasks.DebtCeilingTest do
  use ExUnit.Case, async: false

  alias DebtCeiling.Test.GitRepo

  defmodule Explained do
    @moduledoc false
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :explained
    @impl true
    def findings(_ctx, _opts), do: {:ok, []}
    @impl true
    def option_keys, do: [:flavour]
    @impl true
    def explain(opts), do: "Counts #{opts[:flavour]} things."
  end

  defmodule BadExplained do
    @moduledoc false
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :bad_explained
    @impl true
    def findings(_ctx, _opts), do: {:ok, []}
    @impl true
    def explain(_opts), do: raise("boom")
  end

  @no_config "No .debt_ceiling.exs found. Run `mix igniter.install debt_ceiling`, or create one (see the README)."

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

    %{repo: repo}
  end

  defp config(repo) do
    rules = [
      config_reads: [
        source: DebtCeiling.Sources.Pattern,
        pattern: {:call, Application, :get_env},
        message: "Read config through the Settings module."
      ],
      todo: [source: DebtCeiling.Sources.Regex, regex: ~r/TODO/, glob: "**/*.ex"]
    ]

    GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))
  end

  defp source(repo, reads, todos) do
    body =
      List.duplicate("  def read, do: Application.get_env(:app, :key)\n", reads) ++
        List.duplicate("  # TODO later\n", todos)

    GitRepo.write(repo, "lib/a.ex", "defmodule A do\n#{body}end\n")
  end

  # Runs the task, returning {:ok | {:exit, status}, output lines}.
  defp run(task, args) do
    flush()

    result =
      try do
        Mix.Task.rerun(task, args)
        :ok
      catch
        :exit, {:shutdown, status} -> {:exit, status}
      end

    {result, flush()}
  end

  defp flush(acc \\ []) do
    receive do
      {:mix_shell, kind, [message]} when kind in [:info, :error] ->
        flush([{kind, IO.iodata_to_binary(message)} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp text(lines), do: Enum.map_join(lines, "\n", &elem(&1, 1))

  defp baseline(repo, rule), do: File.read!(Path.join(repo, ".debt_ceiling/#{rule}.txt"))

  describe "mix debt_ceiling" do
    test "without a config exits 1 with the no-config message", %{repo: _repo} do
      assert {{:exit, 1}, lines} = run("debt_ceiling", [])
      assert lines == [error: @no_config]
    end

    test "seeds the baselines and prints each Updated line", %{repo: repo} do
      config(repo)
      source(repo, 2, 1)

      assert {:ok, lines} = run("debt_ceiling", [])
      out = text(lines)
      assert out =~ "Updated .debt_ceiling/config_reads.txt (none -> 2). Commit this change."
      assert out =~ "Updated .debt_ceiling/todo.txt (none -> 1). Commit this change."
      assert baseline(repo, "config_reads") =~ "lib/a.ex\t2"
    end

    test "--rule limits the run to the named rules", %{repo: repo} do
      config(repo)
      source(repo, 2, 1)

      assert {:ok, lines} = run("debt_ceiling", ["--rule", "todo"])
      assert text(lines) =~ "Updated .debt_ceiling/todo.txt (none -> 1)."
      refute File.exists?(Path.join(repo, ".debt_ceiling/config_reads.txt"))
    end

    test "--rule loads the config once", %{repo: repo} do
      rules = [todo: [source: DebtCeiling.Sources.Regex, regex: ~r/TODO/, glob: "**/*.ex"]]

      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        "send(self(), :config_evaluated)\n" <> inspect([rules: rules], limit: :infinity)
      )

      source(repo, 0, 1)

      for task <- ["debt_ceiling", "debt_ceiling.update"] do
        assert {:ok, _} = run(task, ["--rule", "todo"])
        assert_received :config_evaluated
        refute_received :config_evaluated
      end
    end

    test "--rule given twice runs both", %{repo: repo} do
      config(repo)
      source(repo, 1, 1)

      assert {:ok, _} = run("debt_ceiling", ["--rule", "todo", "--rule", "config_reads"])
      assert File.exists?(Path.join(repo, ".debt_ceiling/todo.txt"))
      assert File.exists?(Path.join(repo, ".debt_ceiling/config_reads.txt"))
    end

    test "--rule without a value is an error", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling", ["--rule"])
      assert message =~ "--rule needs a value"
      assert message =~ "valid switches: --check, --base, --rule, --today"
      refute message =~ "invalid switch"
    end

    test "a switch that is not one, and one given a value it cannot take, are told apart", %{
      repo: repo
    } do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling", ["--base"])
      assert message =~ "--base needs a value"

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling", ["--nope"])
      assert message =~ "unknown switch --nope; valid switches: --check, --base, --rule, --today"

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.report", ["--format"])
      assert message =~ "--format needs a value"
    end

    test "--rule with no config prints the no-config message", %{repo: _repo} do
      assert {{:exit, 1}, [error: @no_config]} = run("debt_ceiling", ["--rule", "config_reads"])
    end

    test "--rule with a config that raises prints the load error, not unknown rule", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", "raise \"boom\"\n")

      assert {{:exit, 1}, [{:error, message}]} =
               run("debt_ceiling", ["--rule", "config_reads"])

      assert message =~ "boom"
      refute message =~ "unknown rule"
    end

    test "an unknown rule is an error and exit 1", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, lines} = run("debt_ceiling", ["--rule", "nope"])
      assert [{:error, message}] = lines
      assert message =~ "unknown rule nope; configured rules: "
    end

    test "--check writes nothing and passes when baselines match", %{repo: repo} do
      config(repo)
      source(repo, 2, 1)
      assert {:ok, _} = run("debt_ceiling", [])
      before = baseline(repo, "config_reads")

      assert {:ok, lines} = run("debt_ceiling", ["--check"])
      refute text(lines) =~ "Updated"
      assert baseline(repo, "config_reads") == before
    end

    test "--check exits 1 on an uncommitted fall", %{repo: repo} do
      config(repo)
      source(repo, 3, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      source(repo, 1, 0)

      assert {{:exit, 1}, lines} = run("debt_ceiling", ["--check"])
      assert text(lines) =~ "config_reads"
    end

    test "--check exits 1 naming the file when a call is added without a baseline change", %{
      repo: repo
    } do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      GitRepo.commit(repo, "seed")
      GitRepo.branch(repo, "feature")
      source(repo, 2, 0)
      GitRepo.commit(repo, "rise")

      assert {{:exit, 1}, lines} = run("debt_ceiling", ["--check", "--base", "main"])
      assert text(lines) =~ "lib/a.ex"
    end

    test "--today sets the run date and rejects a bad one", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", ["--today", "2026-01-02"])

      assert {{:exit, 1}, lines} = run("debt_ceiling", ["--today", "next tuesday"])
      assert lines == [error: "--today must be a date like 2026-01-31, got: \"next tuesday\""]
    end

    test "an unknown switch lists the valid ones", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling", ["--bogus"])
      assert message =~ "--bogus"
      assert message =~ "valid switches: --check, --base, --rule, --today"
    end

    test "a stray argument is an error", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling", ["extra"])
      assert message =~ "unexpected argument"
    end
  end

  describe "mix debt_ceiling.update" do
    test "writes a rise and prints the Updated line", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      source(repo, 3, 0)

      assert {:ok, lines} = run("debt_ceiling.update", ["--rule", "config_reads"])
      assert text(lines) =~ "Updated .debt_ceiling/config_reads.txt (1 -> 3). Commit this change."
      assert baseline(repo, "config_reads") =~ "lib/a.ex\t3"
    end

    test "--base writes a rise and reports it, exiting 1 for a hard rule", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      GitRepo.commit(repo, "seed")
      GitRepo.branch(repo, "feature")
      source(repo, 3, 0)

      assert {{:exit, 1}, lines} =
               run("debt_ceiling.update", ["--rule", "config_reads", "--base", "main"])

      out = text(lines)
      assert out =~ "FAIL config_reads"
      assert out =~ "rose from 1 to 3"
      assert out =~ "Updated .debt_ceiling/config_reads.txt (1 -> 3). Commit this change."
      assert baseline(repo, "config_reads") =~ "lib/a.ex\t3"
    end

    test "--rule without a value is an error", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.update", ["--rule"])
      assert message =~ "--rule needs a value"
    end

    test "an unknown rule is an error", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.update", ["--rule", "nope"])
      assert message =~ "unknown rule nope"
      assert message =~ "configured rules: config_reads, todo"
    end

    test "without a config exits 1", %{repo: _repo} do
      assert {{:exit, 1}, [error: @no_config]} = run("debt_ceiling.update", [])
    end

    test "rejects switches it does not take", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.update", ["--check"])
      assert message =~ "valid switches: --rule, --base"
    end
  end

  describe "mix debt_ceiling.report" do
    test "prints the terminal report and writes no baseline", %{repo: repo} do
      config(repo)
      source(repo, 2, 1)

      assert {:ok, lines} = run("debt_ceiling.report", ["--format", "terminal"])
      assert text(lines) =~ "config_reads"
      refute File.exists?(Path.join(repo, ".debt_ceiling"))
    end

    test "--rule limits the rules, and --today is the date it takes for today", %{repo: repo} do
      config(repo)
      source(repo, 2, 1)

      assert {:ok, lines} = run("debt_ceiling.report", ["--rule", "todo"])
      assert text(lines) =~ "todo"
      refute text(lines) =~ "config_reads"

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.report", ["--rule", "nope"])
      assert message =~ "unknown rule nope"

      assert {:ok, _} =
               run("debt_ceiling.report", [
                 "--today",
                 "2099-01-01",
                 "--format",
                 "json",
                 "--out",
                 "r.json"
               ])

      assert %{"today" => "2099-01-01"} = Jason.decode!(File.read!(Path.join(repo, "r.json")))

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.report", ["--today", "soon"])
      assert message =~ "--today must be a date"
    end

    test "defaults to terminal", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, lines} = run("debt_ceiling.report", [])
      assert text(lines) =~ "config_reads"
    end

    test "json needs --out", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, lines} = run("debt_ceiling.report", ["--format", "json"])
      assert lines == [error: "--format json needs --out PATH"]
    end

    test "json is written to --out, creating parent directories", %{repo: repo} do
      config(repo)
      source(repo, 2, 0)

      assert {:ok, lines} =
               run("debt_ceiling.report", ["--format", "json", "--out", "tmp/out/report.json"])

      assert text(lines) =~ "tmp/out/report.json"
      decoded = Jason.decode!(File.read!(Path.join(repo, "tmp/out/report.json")))
      assert decoded["schema"] == 1
      refute File.exists?(Path.join(repo, ".debt_ceiling"))
    end

    test "--out also takes the terminal format", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling.report", ["--out", "report.txt"])
      refute File.read!(Path.join(repo, "report.txt")) =~ "\e["
    end

    test "an unwritable --out is an error", %{repo: repo} do
      config(repo)
      GitRepo.write(repo, "blocker", "file")

      assert {{:exit, 1}, [{:error, message}]} =
               run("debt_ceiling.report", ["--format", "json", "--out", "blocker/report.json"])

      assert message =~ "could not write"
    end

    test "an unknown format is an error", %{repo: repo} do
      config(repo)

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.report", ["--format", "xml"])
      assert message =~ "--format must be terminal or json, got: \"xml\""
    end

    test "--base compares with the base side", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      GitRepo.commit(repo, "seed")
      GitRepo.branch(repo, "feature")

      assert {:ok, lines} = run("debt_ceiling.report", ["--base", "main"])
      assert text(lines) =~ "config_reads"
    end

    test "a failing report still exits 0 (it only reports)", %{repo: repo} do
      config(repo)
      source(repo, 1, 0)
      assert {:ok, _} = run("debt_ceiling", [])
      source(repo, 5, 0)
      assert {:ok, _} = run("debt_ceiling.report", [])
    end

    test "without a config exits 1", %{repo: _repo} do
      assert {{:exit, 1}, [error: @no_config]} = run("debt_ceiling.report", [])
    end
  end

  describe "mix debt_ceiling.explain" do
    test "prints the rule's message, source, policy, tier and paths", %{repo: repo} do
      config(repo)

      assert {:ok, lines} = run("debt_ceiling.explain", ["config_reads"])
      out = text(lines)
      assert out =~ "config_reads"
      assert out =~ "Read config through the Settings module."
      assert out =~ "DebtCeiling.Sources.Pattern"
      assert out =~ "policy: ceiling"
      assert out =~ "tier: hard"
      assert out =~ "paths:"
    end

    test "prints each line of a rule's message, the next ones under the first", %{repo: repo} do
      rules = [todo: [source: :regex, regex: "TODO", message: "One.\n\n  Two.\e[31m\n"]]
      GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))

      assert {:ok, lines} = run("debt_ceiling.explain", ["todo"])

      assert ["  message: One.", "", "      Two.\\x1B[31m", "  source:" <> _] =
               text(lines) |> String.split("\n") |> Enum.slice(1, 4)
    end

    test "says what a rule's allow_rise: allows", %{repo: repo} do
      allow = [to: 24, reason: "tenant migration,\n paid back in January"]
      rules = [todo: [source: :regex, regex: "TODO", allow_rise: allow]]
      GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))

      assert {:ok, lines} = run("debt_ceiling.explain", ["todo"])

      assert ("  allow_rise: a rise of the total against the base branch is reviewed, not refused, " <>
                "up to 24, for any pull request until the line is deleted: " <>
                "tenant migration, paid back in January") in String.split(
               text(lines),
               "\n"
             )
    end

    test "says what the runner leaves out for a source that does not take allowed_in: itself",
         %{repo: repo} do
      rules = [
        todo: [
          source: Mix.Tasks.DebtCeilingTest.Explained,
          policy: :signal,
          allowed_in: ["lib/gen/**"],
          exempt_marker: "seam:"
        ]
      ]

      GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))

      assert {:ok, lines} = run("debt_ceiling.explain", ["todo"])
      assert "  allowed_in: lib/gen/**" in String.split(text(lines), "\n")
      assert "  exempt_marker: \"seam:\"" in String.split(text(lines), "\n")
    end

    test "a rule with no paths says (none)", %{repo: repo} do
      rules = [todo: [source: :regex, regex: "TODO", paths: []]]
      GitRepo.write(repo, ".debt_ceiling.exs", inspect([rules: rules], limit: :infinity))

      assert {:ok, lines} = run("debt_ceiling.explain", ["todo"])
      assert "  paths: (none)" in String.split(text(lines), "\n")
    end

    test "explains a built-in pattern rule: what it counts", %{repo: repo} do
      config(repo)

      assert {:ok, lines} = run("debt_ceiling.explain", ["config_reads"])
      assert text(lines) =~ "Counts each call to Application.get_env"
    end

    test "includes the source's explain text when it defines one", %{repo: repo} do
      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(
          [
            rules: [
              x: [source: Mix.Tasks.DebtCeilingTest.Explained, policy: :signal, flavour: :mild]
            ]
          ],
          limit: :infinity
        )
      )

      assert {:ok, lines} = run("debt_ceiling.explain", ["x"])
      assert text(lines) =~ "Counts mild things."
    end

    test "a source whose explain/1 raises is an error naming it, not a crash", %{repo: repo} do
      GitRepo.write(
        repo,
        ".debt_ceiling.exs",
        inspect(rules: [x: [source: Mix.Tasks.DebtCeilingTest.BadExplained, policy: :signal]])
      )

      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.explain", ["x"])
      assert message =~ "Mix.Tasks.DebtCeilingTest.BadExplained.explain/1 raised: boom"
    end

    test "an unknown rule lists the configured ones", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.explain", ["nope"])
      assert message =~ "unknown rule nope; configured rules: "
      assert message =~ "config_reads"
    end

    test "needs exactly one rule", %{repo: repo} do
      config(repo)
      assert {{:exit, 1}, [{:error, message}]} = run("debt_ceiling.explain", [])
      assert message =~ "usage: mix debt_ceiling.explain RULE"
    end

    test "without a config exits 1", %{repo: _repo} do
      assert {{:exit, 1}, [error: @no_config]} = run("debt_ceiling.explain", ["x"])
    end
  end
end
