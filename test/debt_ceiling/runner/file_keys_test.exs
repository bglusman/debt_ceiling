defmodule DebtCeiling.Runner.FileKeysTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # `allowed_in:` and `exempt_marker:` are keys of every rule on a source that reads files: the runner
  # applies them, so a source does nothing for them.

  alias DebtCeiling.Config
  alias DebtCeiling.Test.GitRepo

  defmodule TodoSource do
    @moduledoc false
    # One finding per line that says TODO, in the files the runner gives it.
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :todo
    @impl true
    def default_policy, do: :ceiling

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       for file <- ctx.files,
           {text, line} <- ctx.root |> Path.join(file) |> File.read!() |> lines(),
           String.contains?(text, "TODO") do
         DebtCeiling.Finding.new(
           rule: ctx.rule.name,
           kind: :todo,
           file: file,
           line: line,
           message: "t"
         )
       end}
    end

    defp lines(text), do: text |> String.split("\n") |> Enum.with_index(1)
  end

  defmodule OwnKeysSource do
    @moduledoc false
    # Takes the keys itself: the runner leaves them to it.
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :own
    @impl true
    def default_policy, do: :ceiling
    @impl true
    def option_keys, do: [:allowed_in, :exempt_marker]

    @impl true
    def findings(ctx, opts) do
      send(self(), {:own_keys, opts, ctx.files})

      findings =
        for file <- ctx.files do
          DebtCeiling.Finding.new(
            rule: ctx.rule.name,
            kind: :own,
            file: file,
            line: 1,
            message: "o"
          )
        end

      {:ok, findings}
    end
  end

  defmodule OddSource do
    @moduledoc false
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :odd
    @impl true
    def default_policy, do: :ceiling

    @impl true
    def findings(ctx, _opts) do
      {:ok,
       [
         DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :odd, file: "lib/a.ex", message: "o"),
         DebtCeiling.Finding.new(
           rule: ctx.rule.name,
           kind: :odd,
           file: "not/there.ex",
           line: 3,
           message: "o"
         )
       ]}
    end
  end

  defp write_files(repo) do
    GitRepo.write(
      repo,
      "lib/a.ex",
      "# TODO one\nx = 1 # TODO two # seam: ok\n# seam: fine\n# TODO three\n"
    )

    GitRepo.write(repo, "lib/b.ex", "# TODO four\n")
    GitRepo.write(repo, "lib/gen/c.ex", "# TODO five\n")
    GitRepo.commit(repo, "files")
  end

  defp total(repo, rule_opts, rule \\ :todo) do
    config(repo, [{rule, [source: TodoSource] ++ rule_opts}])
    outcome(run!(repo, mode: :check), rule).total
  end

  describe "allowed_in:" do
    test "the files it names are not given to the source", %{repo: repo} do
      write_files(repo)
      assert total(repo, []) == 5
      assert total(repo, allowed_in: ["lib/b.ex"]) == 4
      assert total(repo, allowed_in: ["lib/gen/**", "./lib/b.ex"]) == 3
      assert total(repo, allowed_in: ["lib/**"]) == 0
    end

    test "is checked when the config loads", %{repo: repo} do
      for bad <- ["lib/a.ex", [:lib], ["lib/[a"]] do
        keyword = [rules: [todo: [source: TodoSource, allowed_in: bad]]]
        assert {:error, message} = Config.from_keyword(keyword, repo)
        assert message =~ "allowed_in"
      end
    end
  end

  describe "allowed_in: for a source that lists files of its own" do
    test "findings whose own file is allowed are dropped too", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "# x\n")
      GitRepo.commit(repo, "files")

      # OddSource names lib/a.ex and not/there.ex whatever the files it is given.
      config(repo, odd: [source: OddSource, allowed_in: ["not/**"]])
      assert outcome(run!(repo, mode: :check), :odd).total == 1

      config(repo, odd: [source: OddSource, allowed_in: ["not/**", "lib/a.ex"]])
      assert outcome(run!(repo, mode: :check), :odd).total == 0
    end
  end

  describe "exempt_marker:" do
    test "a finding on a line with the marker is dropped, and one after a comment line of it", %{
      repo: repo
    } do
      write_files(repo)
      assert total(repo, exempt_marker: "seam:") == 3
    end

    test "a marker after code exempts its own line only", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "x = 1 # seam:\nTODO\ny = 2 # TODO # seam: here\n")
      GitRepo.commit(repo, "files")
      assert total(repo, exempt_marker: "seam:") == 1
    end

    test "a marker in a comment alone on its line exempts that line and the next", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "  # seam: why\nTODO\nTODO\n# TODO seam:\nTODO\n")
      GitRepo.commit(repo, "files")
      assert total(repo, exempt_marker: "seam:") == 1
    end

    test "a marker that is in no comment exempts nothing: a string, a heredoc", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", ~s|x = "# seam:"\nTODO\ny = """\n# seam:\n"""\nTODO\n|)
      GitRepo.commit(repo, "files")
      assert total(repo, exempt_marker: "seam:") == 2
    end

    test "a trailing marker after a bare closing line exempts its line only", %{repo: repo} do
      GitRepo.write(repo, "lib/e/x.ex", "f(\n  1\n) # seam:\nTODO # BAD\n")
      GitRepo.commit(repo, "files")
      assert total(repo, exempt_marker: "seam:") == 1
    end

    test "a regex is matched against the comment's text from its #: a reason can be required",
         %{repo: repo} do
      GitRepo.write(
        repo,
        "lib/a.ex",
        "TODO # trust: because\nTODO # trust:\nTODO # trust\n# trust: ok\nTODO\n"
      )

      GitRepo.commit(repo, "files")
      assert total(repo, exempt_marker: ~r/^#\s*trust:\s*\S/) == 2
    end

    test "a changed marker is a changed rule under --base", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "TODO # seam:\n")
      config(repo, todo: [source: TodoSource, exempt_marker: "seam:"])
      GitRepo.commit(repo, "main")
      GitRepo.branch(repo, "feature")
      config(repo, todo: [source: TodoSource, exempt_marker: ~r/seam:/])
      GitRepo.commit(repo, "feature")

      assert %{lifecycle: %{changed_rules: [:todo]}} = run!(repo, mode: :check, base: "main")
    end

    test "the regex source takes the marker the same way", %{repo: repo} do
      GitRepo.write(repo, "docs/a.sql", "x -- TODO seam:\n-- seam:\nTODO\nTODO\n")
      GitRepo.write(repo, "docs/b.js", "a(\n) // seam:\nTODO // BAD\n/* seam: */ TODO\nTODO\n")
      GitRepo.commit(repo, "files")

      config(repo,
        todo: [
          source: :regex,
          regex: ~r/TODO/,
          glob: "**/*.{sql,js}",
          paths: ["docs"],
          exempt_marker: "seam:"
        ]
      )

      # a.sql: lines 1 to 3 are exempt and line 4 counts; b.js: a comment that starts the line (`/*`)
      # exempts lines 4 and 5, and line 3 counts.
      assert outcome(run!(repo, mode: :check), :todo).total == 2
    end

    test "a finding with no line, or in a file that is not there, is kept", %{repo: repo} do
      GitRepo.write(repo, "lib/a.ex", "# seam:\n")
      GitRepo.commit(repo, "files")
      config(repo, odd: [source: OddSource, exempt_marker: "seam:"])
      assert outcome(run!(repo, mode: :check), :odd).total == 2
    end

    test "must be a non-empty string, or a regex that matches no empty text", %{repo: repo} do
      for bad <- [:seam, "", ["a"], ~r/x*/, ~r//] do
        keyword = [rules: [todo: [source: TodoSource, exempt_marker: bad]]]
        assert {:error, message} = Config.from_keyword(keyword, repo)
        assert message =~ "exempt_marker"
      end
    end

    test "works with allowed_in: both apply", %{repo: repo} do
      write_files(repo)
      assert total(repo, allowed_in: ["lib/b.ex"], exempt_marker: "seam:") == 2
    end
  end

  describe "a source that takes the keys itself" do
    test "gets them, and the files, whole", %{repo: repo} do
      write_files(repo)
      config(repo, own: [source: OwnKeysSource, allowed_in: ["lib/b.ex"], exempt_marker: "x"])
      outcome = outcome(run!(repo, mode: :check), :own)
      assert outcome.total == 3
      assert_received {:own_keys, opts, ["lib/a.ex", "lib/b.ex", "lib/gen/c.ex"]}
      assert opts[:allowed_in] == ["lib/b.ex"]
    end
  end

  describe "the built-in sources" do
    test "keep their own reading of the keys", %{repo: repo} do
      GitRepo.write(
        repo,
        "lib/a.ex",
        "defmodule A do\n  def f, do: Process.put(:a, 1) # seam:\nend\n"
      )

      GitRepo.commit(repo, "files")
      config(repo, p: [source: DebtCeiling.Sources.Pattern, pattern: {:call, Process, :put}])
      assert outcome(run!(repo, mode: :check), :p).total == 1

      config(repo,
        p: [
          source: DebtCeiling.Sources.Pattern,
          pattern: {:call, Process, :put},
          exempt_marker: "seam:"
        ]
      )

      assert outcome(run!(repo, mode: :check), :p).total == 0
    end

    test "debt tags refuse them", %{repo: repo} do
      for key <- [:allowed_in, :exempt_marker] do
        keyword = [rules: [t: [source: :debt_tags, strict: true] ++ [{key, ["x"]}]]]
        assert {:error, message} = Config.from_keyword(keyword, repo)
        assert message =~ inspect(key)
      end
    end
  end
end
