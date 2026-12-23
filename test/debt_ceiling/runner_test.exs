defmodule DebtCeiling.RunnerTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # What the runner makes of its sources, the config and its options. `test/debt_ceiling/runner/` has the
  # modes, the base side and grouped ceilings.

  alias DebtCeiling.{Outcome, Report, Runner}
  alias DebtCeiling.Test.{GitRepo, StubSource}

  defmodule FilesSource do
    @moduledoc false
    # One finding per file the runner gives it; `glob:` is its file_glob/1 (absent: no callback).
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :files
    @impl true
    def default_policy, do: :signal
    @impl true
    def option_keys, do: [:glob]
    @impl true
    def file_glob(opts), do: Keyword.fetch!(opts, :glob)

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       Enum.map(
         ctx.files,
         &DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :f, file: &1, message: "f")
       )}
    end
  end

  defmodule DefaultFilesSource do
    @moduledoc false
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :default_files
    @impl true
    def default_policy, do: :signal

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       Enum.map(
         ctx.files,
         &DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :f, file: &1, message: "f")
       )}
    end
  end

  describe "a failing source" do
    test "is :fail for a hard rule with the error text, and nothing is written", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :debt)
      stub(repo, %{debt: {:error, "lib/a.ex:3: syntax error"}})

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)

        assert %Outcome{status: :fail, error: "lib/a.ex:3: syntax error", total: nil} =
                 outcome(report, :debt)

        assert report.written == []
        assert baseline_text(repo, :debt) == before
      end
    end

    test "is :review for a reviewed rule and for an advisory one", %{repo: repo} do
      config(repo, rev: [tier: :reviewed], adv: [tier: :advisory])
      stub(repo, %{rev: {:error, "bad"}, adv: {:error, "bad"}})

      report = run!(repo, mode: :local)

      assert %Outcome{status: :review, error: "bad"} = outcome(report, :rev)
      assert %Outcome{status: :review, error: "bad", violation: false} = outcome(report, :adv)
      assert report.written == []
      assert Report.exit_status(report) == 0
    end

    test "a source that raises or returns garbage fails with a message", %{repo: repo} do
      GitRepo.write(repo, "stub_findings.exs", "raise \"exploded\"")
      config(repo, debt: [])

      assert %Outcome{status: :fail, error: error} = outcome(run!(repo, []), :debt)
      assert error =~ "DebtCeiling.Test.StubSource.findings/2 raised"
      assert error =~ "exploded"
    end

    test "a malformed return from a source fails with a message saying what came back", %{
      repo: repo
    } do
      config(repo, debt: [])

      for {raw, error} <- [
            {{:ok, [:not_a_finding]},
             "DebtCeiling.Test.StubSource.findings/2 returned something other than findings"},
            {{:ok,
              [
                DebtCeiling.Finding.new(
                  rule: :debt,
                  kind: :k,
                  file: "lib/a.ex",
                  message: "m",
                  line: {1, 2}
                )
              ]},
             "DebtCeiling.Test.StubSource.findings/2 returned a finding whose line is not a number: {1, 2}"},
            {{:error, :enoent}, ":enoent"},
            {{:ok, [], [:note]},
             "DebtCeiling.Test.StubSource.findings/2 returned notes that are not a list of strings: [:note]"},
            {{:ok, [], ["a" | "b"]},
             "DebtCeiling.Test.StubSource.findings/2 returned notes that are not a list of strings: [\"a\" | \"b\"]"},
            {:nonsense,
             "DebtCeiling.Test.StubSource.findings/2 returned :nonsense; expected {:ok, findings}, {:ok, findings, notes} or {:error, message}"}
          ] do
        GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: {:raw, raw}}))
        assert %Outcome{status: :fail, error: ^error} = outcome(run!(repo, []), :debt)
      end
    end

    test "a project that does not compile fails the rule whatever its tier", %{repo: repo} do
      config(repo, adv: [tier: :advisory], rev: [tier: :reviewed], sig: [policy: :signal])
      raw = {:raw, {:error, {:not_compiled, "no compile"}}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{adv: raw, rev: raw, sig: raw}))

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)
        assert report.written == []

        for rule <- [:adv, :rev, :sig] do
          assert %Outcome{status: :fail, error: "no compile", violation: false} =
                   outcome(report, rule)
        end
      end
    end

    test "a source's notes are the outcome's last\
, whatever the policy, HEAD's only",
         %{
           repo: repo
         } do
      config(repo, debt: [], led: [policy: :ledger], sig: [policy: :signal])
      raw = {:raw, {:ok, [], ["at the base"]}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: raw, led: raw, sig: raw}))
      base = GitRepo.commit(repo, "base")
      raw = {:raw, {:ok, [], ["one", "two"]}}
      GitRepo.write(repo, "stub_findings.exs", inspect(%{debt: raw, led: raw, sig: raw}))

      report = run!(repo, base: base)

      for rule <- [:debt, :led, :sig] do
        assert %Outcome{status: status, notes: notes} = outcome(report, rule)
        assert status == :pass
        assert Enum.take(notes, -2) == ["one", "two"]
        refute "at the base" in notes
      end
    end
  end

  describe "finding keys" do
    test "a key that is not a non-empty list of strings fails the rule, not the run", %{
      repo: repo
    } do
      config(repo, debt: [], led: [policy: :ledger], sig: [policy: :signal])

      for key <- [[:atom], "lib/a.ex", [], [1], ["a" | "b"]] do
        findings = [[file: "lib/a.ex", key: key]]

        GitRepo.write(
          repo,
          "stub_findings.exs",
          inspect(%{debt: findings, led: findings, sig: findings})
        )

        report = run!(repo, mode: :check)

        for rule <- [:debt, :led, :sig] do
          assert %Outcome{error: error} = outcome(report, rule)

          assert error ==
                   "DebtCeiling.Test.StubSource.findings/2 returned a finding whose key is not " <>
                     "a non-empty list of strings: #{inspect(key)}"
        end
      end
    end
  end

  describe "finding counts" do
    test "a count that is not a non-negative integer fails the rule, not the run", %{repo: repo} do
      config(repo, debt: [], led: [policy: :ledger], sig: [policy: :signal])

      for count <- [-1, 1.5, "3", nil, :many] do
        findings = [[file: "lib/a.ex", count: count]]

        GitRepo.write(
          repo,
          "stub_findings.exs",
          inspect(%{debt: findings, led: findings, sig: findings})
        )

        for mode <- [:local, :check, :update] do
          report = run!(repo, mode: mode)

          for rule <- [:debt, :led, :sig] do
            assert %Outcome{error: error, status: status} = outcome(report, rule)
            assert status in [:fail, :review]

            assert error ==
                     "DebtCeiling.Test.StubSource.findings/2 returned a finding whose count is " <>
                       "not a non-negative integer: #{inspect(count)}"
          end

          assert report.written == []
        end
      end
    end

    test "a ceiling counts the sum of the counts, and writes it", %{repo: repo} do
      config(repo, debt: [])

      GitRepo.write(
        repo,
        "stub_findings.exs",
        inspect(%{debt: [[file: "lib/a.ex", count: 30], [file: "lib/a.ex", count: 12]]})
      )

      report = run!(repo, mode: :update)
      assert %Outcome{total: 42, status: :pass} = outcome(report, :debt)
      assert committed(repo, :debt).rows == %{["lib/a.ex"] => 42}
    end
  end

  describe "configured paths" do
    defp config_with_paths(repo, top, rules) do
      rules =
        Enum.map(rules, fn {name, spec} -> {name, Keyword.put_new(spec, :source, StubSource)} end)

      GitRepo.write(repo, ".debt_ceiling.exs", inspect(top ++ [rules: rules], limit: :infinity))
    end

    test "a configured path that does not exist fails the rule at its tier, writing nothing", %{
      repo: repo
    } do
      GitRepo.write(repo, "lib/a.ex", "")

      config_with_paths(repo, [paths: ["lib", "lib/typo"]],
        hard: [],
        rev: [tier: :reviewed],
        adv: [tier: :advisory],
        led: [policy: :ledger, tier: :hard],
        sig: [policy: :signal, tier: :hard]
      )

      baseline(repo, :hard, %{"lib/a.ex" => 2})
      before = baseline_text(repo, :hard)
      stub(repo, %{hard: %{"lib/a.ex" => 1}})

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)
        error = "configured path lib/typo does not exist"

        assert %Outcome{status: :fail, error: ^error, total: nil} = outcome(report, :hard)
        # No committed baseline for these two, which --check fails whatever the tier.
        status = if mode == :check, do: :fail, else: :review

        assert %Outcome{status: ^status, error: ^error} = outcome(report, :rev)
        assert %Outcome{status: ^status, error: ^error} = outcome(report, :adv)
        assert %Outcome{status: :fail, error: ^error} = outcome(report, :led)
        assert %Outcome{status: :fail, error: ^error} = outcome(report, :sig)
        assert report.written == []
        assert baseline_text(repo, :hard) == before
      end
    end

    test "a rule's own missing path fails it; several are named together", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "")
      config_with_paths(repo, [], own: [paths: ["src", "./lib/", "test/x.ex"]], other: [])
      baseline(repo, :other, %{})

      report = run!(repo, mode: :check)

      assert %Outcome{status: :fail, error: "configured paths src, test/x.ex do not exist"} =
               outcome(report, :own)

      assert %Outcome{status: :pass, error: nil} = outcome(report, :other)
    end

    @tag :unreadable_dir
    test "an unreadable directory fails the rule and leaves the baseline, whatever the source", %{
      repo: repo
    } do
      GitRepo.write(repo, "lib/a.ex", "")
      GitRepo.write(repo, "lib/sub/b.ex", "")
      config(repo, hard: [], adv: [tier: :advisory])
      baseline(repo, :hard, %{"lib/a.ex" => 2})
      stub(repo, %{hard: %{"lib/a.ex" => 1}})
      before = baseline_text(repo, :hard)
      File.chmod!(Path.join(repo, "lib/sub"), 0o000)
      on_exit(fn -> File.chmod(Path.join(repo, "lib/sub"), 0o755) end)

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)
        assert %Outcome{status: :fail, error: error, total: nil} = outcome(report, :hard)
        assert error =~ "cannot read lib/sub: permission denied"
        assert report.written == []
        assert baseline_text(repo, :hard) == before
      end
    end

    test "a project none of whose default paths exists fails the rule, with the remedy", %{
      repo: repo
    } do
      File.rmdir!(Path.join(repo, "lib"))
      config(repo, debt: [], own: [paths: ["src"]])
      baseline(repo, :debt, %{})
      before = baseline_text(repo, :debt)

      for mode <- [:local, :check, :update] do
        report = run!(repo, mode: mode)

        assert %Outcome{status: :fail, error: error, total: nil} = outcome(report, :debt)
        assert error == "none of the default paths exists (lib): set paths: in .debt_ceiling.exs"
        assert baseline_text(repo, :debt) == before
      end

      # With a path of its own a rule is not about the default paths.
      File.mkdir_p!(Path.join(repo, "src"))
      assert %Outcome{error: nil} = outcome(run!(repo, mode: :check), :own)
    end

    test "renaming lib in a branch fails --check --base, whatever the totals", %{repo: repo} do
      config(repo, debt: [])
      GitRepo.write(repo, "lib/a.ex", "")
      baseline(repo, :debt, %{"lib/a.ex" => 1})
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "rename")
      GitRepo.git(repo, ["mv", "lib", "src"])
      baseline(repo, :debt, %{"src/a.ex" => 1})
      stub(repo, %{debt: %{}})
      GitRepo.commit(repo, "lib is src")

      report = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, error: "none of the default paths exists" <> _} =
               outcome(report, :debt)
    end

    test "an umbrella's apps without a lib are not missing paths while another has one", %{
      repo: repo
    } do
      File.rmdir!(Path.join(repo, "lib"))
      GitRepo.write(repo, "apps/one/lib/a.ex", "")
      GitRepo.write(repo, "apps/two/mix.exs", "")
      config(repo, debt: [])
      baseline(repo, :debt, %{})

      assert %Outcome{status: :pass, error: nil} = outcome(run!(repo, mode: :check), :debt)
    end

    test "a branch that deletes a configured directory still gets a report against its base", %{
      repo: repo
    } do
      GitRepo.write(repo, "lib/legacy/a.ex", "")
      config_with_paths(repo, [paths: ["lib/legacy"]], debt: [])
      baseline(repo, :debt, %{"lib/legacy/a.ex" => 1})
      stub(repo, %{debt: %{"lib/legacy/a.ex" => 1}})
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      File.rm_rf!(Path.join(repo, "lib/legacy"))
      stub(repo, %{debt: %{}})
      GitRepo.commit(repo, "delete legacy")

      report = run!(repo, mode: :check, base: "main")

      assert %Outcome{status: :fail, error: "configured path lib/legacy does not exist"} =
               outcome(report, :debt)
    end
  end

  describe "ledger and signal rules" do
    test "a ledger rule reports every finding with no base to compare with", %{repo: repo} do
      config(repo, led: [policy: :ledger])
      stub(repo, %{led: %{"lib/a.ex" => 2}})

      report = run!(repo, mode: :local)

      assert %Outcome{
               status: :pass,
               policy: :ledger,
               total: 2,
               notes: ["no base to compare with: run with --base REF"]
             } =
               outcome(report, :led)

      assert report.written == []
      refute File.exists?(Path.join(repo, ".debt_ceiling/led.txt"))
    end

    test "a signal rule counts violating findings", %{repo: repo} do
      config(repo, sig: [policy: :signal, tier: :hard])

      GitRepo.write(
        repo,
        "stub_findings.exs",
        inspect(%{
          sig: [[file: "lib/a.ex", violation: true], [file: "lib/b.ex", data: %{violation: true}]]
        })
      )

      assert %Outcome{status: :fail, total: 1} = outcome(run!(repo, []), :sig)
    end
  end

  describe "the files a source reads" do
    test "are selected with its file_glob/1, or Elixir source without one", %{repo: repo} do
      for f <- ["lib/a.ex", "lib/b.exs", "lib/c.sql", "lib/d/e.sql", "priv/f.sql"],
          do: GitRepo.write(repo, f, "x\n")

      config(repo,
        sql: [source: FilesSource, glob: "**/*.sql", exclude: ["lib/d"]],
        ex: [source: DefaultFilesSource]
      )

      report = run!(repo, [])
      assert Enum.map(outcome(report, :sql).findings, & &1.file) == ["lib/c.sql"]
      assert Enum.map(outcome(report, :ex).findings, & &1.file) == ["lib/a.ex", "lib/b.exs"]
    end

    test "a regex rule's glob: selects its files under the rule's paths", %{repo: repo} do
      for f <- ["lib/a.ex", "lib/b.sql", "priv/c.sql"], do: GitRepo.write(repo, f, "TODO\n")

      config(repo,
        todo: [source: :regex, regex: "TODO", glob: "**/*.sql", paths: ["lib", "priv"]]
      )

      report = run!(repo, mode: :check)
      assert Enum.map(outcome(report, :todo).findings, & &1.file) == ["lib/b.sql", "priv/c.sql"]
    end

    test "a file_glob/1 that is not a valid glob, or raises, fails the rule", %{repo: repo} do
      for glob <- ["{a", :not_a_string] do
        config(repo, bad: [source: FilesSource, glob: glob, tier: :hard])

        assert %Outcome{status: :fail, error: msg} = outcome(run!(repo, []), :bad)
        assert msg =~ "DebtCeiling.RunnerTest.FilesSource.file_glob/1 returned #{inspect(glob)}"
      end

      config(repo, bad: [source: FilesSource, tier: :hard])
      assert %Outcome{status: :fail, error: msg} = outcome(run!(repo, []), :bad)
      assert msg =~ "DebtCeiling.RunnerTest.FilesSource.file_glob/1 raised"
    end
  end

  describe "fingerprints" do
    test "every finding a source returns carries one, whatever the policy; a given one is kept",
         %{repo: repo} do
      findings = [
        [file: "lib/a.ex"],
        [file: "lib/a.ex"],
        [file: "lib/b.ex", fingerprint: "given"]
      ]

      config(repo, ceil: [], sig: [policy: :signal])
      GitRepo.write(repo, "stub_findings.exs", inspect(%{ceil: findings, sig: findings}))

      report = run!(repo, mode: :check)

      for rule <- [:ceil, :sig] do
        fps = Enum.map(outcome(report, rule).findings, & &1.fingerprint)
        assert [a1, a2, "given"] = fps
        assert a1 =~ ~r/\A[0-9a-f]{64}\z/ and a2 =~ ~r/\A[0-9a-f]{64}\z/
        refute a1 == a2
      end
    end
  end

  describe "options" do
    test ":rules limits which rules run and which baselines are written", %{repo: repo} do
      config(repo, a: [], b: [])
      stub(repo, %{a: %{"lib/a.ex" => 1}, b: %{"lib/b.ex" => 1}})

      report = run!(repo, mode: :update, rules: [:b])

      assert Enum.map(report.outcomes, & &1.rule) == [:b]
      assert report.written == [{:b, nil, 1}]
      refute File.exists?(Path.join(repo, ".debt_ceiling/a.txt"))
    end

    test "an empty rules list is an error", %{repo: repo} do
      config(repo, a: [])

      assert Runner.run(repo, rules: []) == {:error, "rules: [] selects no rules"}
    end

    test "an unknown rule name is an error", %{repo: repo} do
      config(repo, a: [])

      assert {:error, message} = Runner.run(repo, rules: [:a, :nope])
      assert message == "unknown rule nope; configured rules: a"
    end

    test "today defaults to the current date and can be set", %{repo: repo} do
      config(repo, a: [])

      assert run!(repo, []).today == Date.utc_today()
      assert run!(repo, today: ~D[2026-01-02]).today == ~D[2026-01-02]
    end

    test "bad options are errors", %{repo: repo} do
      config(repo, a: [])

      assert {:error, message} = Runner.run(repo, mode: :fix)
      assert message =~ ":fix"
      assert {:error, _} = Runner.run(repo, rules: "a")
      assert {:error, _} = Runner.run(repo, base: :main)
      assert {:error, _} = Runner.run(repo, today: "2026-01-01")
      assert {:error, message} = Runner.run(repo, colour: true)
      assert message =~ ":colour"
    end

    test "an error about the base is one line, whatever the ref says", %{repo: repo} do
      config(repo, a: [])

      assert {:error, message} = Runner.run(repo, base: "nope\nFAIL forged\e[31m")
      refute message =~ "\n"
      refute message =~ "\e"
      assert message =~ "nope\\nFAIL forged\\x1B[31m"
    end

    test "the root is expanded, so a trailing slash or a relative path works", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})

      report = run!(repo, mode: :local, base: nil)
      assert report.root == repo

      relative = Path.relative_to(repo, File.cwd!(), force: true)
      assert run!(repo <> "/", []).root == repo
      assert run!(relative, []).root == repo
    end

    test "a write error names the baseline relative to the root", %{repo: repo} do
      config(repo, debt: [])
      stub(repo, %{debt: %{"lib/a.ex" => 1}})
      GitRepo.write(repo, ".debt_ceiling", "a file, not a directory\n")

      for root <- [repo, repo <> "/"] do
        assert %Outcome{status: :fail, error: "cannot create .debt_ceiling: " <> _} =
                 outcome(run!(root, mode: :update), :debt)
      end
    end

    test "a rule name that leaves .debt_ceiling/ is refused before anything is written", %{
      repo: repo
    } do
      project = Path.join(repo, "a/b")
      File.mkdir_p!(project)
      config(project, "../../escaped": [])
      stub(project, %{"../../escaped": %{"lib/a.ex" => 1}})

      assert {:error, message} = Runner.run(project, mode: :local)
      assert message =~ ~s(rule :"../../escaped")
      assert Path.wildcard(Path.join(repo, "**/escaped.txt"), match_dot: true) == []
    end

    test "config: runs an already-loaded config instead of loading the file", %{repo: repo} do
      config(repo, debt: [])
      baseline(repo, :debt, %{})
      {:ok, loaded} = DebtCeiling.Config.load(repo)
      GitRepo.write(repo, ".debt_ceiling.exs", "raise \"not read\"")

      assert %Outcome{status: :pass} = outcome(run!(repo, mode: :check, config: loaded), :debt)

      assert {:error, "config must be a DebtCeiling.Config, got: [rules: []]"} =
               Runner.run(repo, config: [rules: []])
    end

    test "config: whose root is another tree is an error", %{repo: repo} do
      config(repo, debt: [])
      {:ok, loaded} = DebtCeiling.Config.load(repo)
      other = GitRepo.new()
      on_exit(fn -> GitRepo.cleanup(other) end)

      assert {:error, message} = Runner.run(other, config: loaded)

      assert message ==
               "config root #{Path.expand(repo)} does not match run root #{Path.expand(other)}"

      assert {:ok, %Report{}} =
               Runner.run(Path.join(repo, "../#{Path.basename(repo)}"), config: loaded)
    end

    test "deadlines: that fail the run need a rule on debt tags", %{repo: repo} do
      note =
        "deadlines: [on_due: :fail] checks nothing: no rule has source: :debt_tags, which counts the " <>
          "calls of tagged code"

      for {deadlines, notes} <- [{"deadlines: [on_due: :fail], ", [note]}, {"", []}] do
        GitRepo.write(
          repo,
          ".debt_ceiling.exs",
          "[" <> deadlines <> "rules: [todos: [source: :regex, regex: ~r/TODO/, paths: []]]]"
        )

        assert run!(repo, []).notes == notes
      end
    end

    test "no config is the install message", %{repo: repo} do
      assert Runner.run(repo, []) ==
               {:error,
                "No .debt_ceiling.exs found. Run `mix igniter.install debt_ceiling`, or create one (see the README)."}
    end

    test "a broken config is its error", %{repo: repo} do
      GitRepo.write(repo, ".debt_ceiling.exs", "[rules: [a: [tier: :hard]]]")

      assert {:error, message} = Runner.run(repo, [])
      assert message =~ "rule :a"
    end
  end

  describe "Report.exit_status/1" do
    defp report(mode, outcomes), do: %Report{root: "/r", mode: mode, outcomes: outcomes}

    defp ceiling(status, total, baseline_total) do
      %Outcome{
        rule: :r,
        policy: :ceiling,
        tier: :hard,
        status: status,
        total: total,
        baseline_total: baseline_total
      }
    end

    test "is 1 for any :fail and 0 otherwise" do
      assert Report.exit_status(report(:local, [])) == 0
      assert Report.exit_status(report(:local, [ceiling(:review, 1, 1)])) == 0
      assert Report.exit_status(report(:local, [ceiling(:pass, 1, 1), ceiling(:fail, 2, 1)])) == 1
    end

    test "reads only the statuses: the runner decides an uncommitted fall is a :fail" do
      assert Report.exit_status(report(:check, [ceiling(:pass, 1, 2)])) == 0
      assert Report.exit_status(report(:check, [ceiling(:fail, 1, 2)])) == 1
    end
  end
end
