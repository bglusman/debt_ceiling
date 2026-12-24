defmodule DebtCeiling.Runner.SharedWorkTest do
  use DebtCeiling.Test.RunnerCase, async: true

  # The rules of a run read, parse and list once, however many of them there are; the base side is
  # another checkout and never shares with HEAD.

  alias DebtCeiling.Test.GitRepo

  defmodule ParseSource do
    @moduledoc false
    # A finding per file, whose message is the AST of the file as the source saw it. With `rewrite:` the
    # source writes that text to the file afterwards, so a later rule that read it again would see it.
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :parse
    @impl true
    def default_policy, do: :ledger
    @impl true
    def option_keys, do: [:rewrite]

    @impl true
    def findings(ctx, opts) do
      found =
        for file <- ctx.files do
          assert_ok = DebtCeiling.Context.parse_file(ctx, file)
          {:ok, ast, _comments} = assert_ok
          if opts[:rewrite], do: File.write!(Path.join(ctx.root, file), opts[:rewrite])

          DebtCeiling.Finding.new(
            rule: ctx.rule.name,
            kind: :parse,
            file: file,
            message: Macro.to_string(ast)
          )
        end

      {:ok, found}
    end
  end

  defmodule Probe do
    @moduledoc false
    # One finding that says how many parses the run holds when this rule starts. It asks for no file.
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :probe
    @impl true
    def default_policy, do: :signal

    @impl true
    def findings(ctx, _opts) do
      kept = length(:ets.match_object(ctx.once, {{:parse, :_, :_, :_}, :_, :_}))

      {:ok,
       [DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :probe, file: "x", message: "#{kept}")]}
    end
  end

  test "a file parsed for one rule is not parsed again for the next", %{repo: repo} do
    GitRepo.write(repo, "lib/a.ex", "f(1)\n")
    GitRepo.commit(repo, "a")

    config(repo,
      first: [source: ParseSource, rewrite: "g(2)\n", policy: :signal],
      second: [source: ParseSource, policy: :signal]
    )

    report = run!(repo, mode: :check)
    assert [%{message: "f(1)"}] = outcome(report, :first).findings
    assert [%{message: "f(1)"}] = outcome(report, :second).findings
  end

  test "a run does not remember the last one", %{repo: repo} do
    GitRepo.write(repo, "lib/a.ex", "f(1)\n")
    GitRepo.commit(repo, "a")
    config(repo, first: [source: ParseSource, policy: :signal])
    assert [%{message: "f(1)"}] = outcome(run!(repo, mode: :check), :first).findings

    GitRepo.write(repo, "lib/a.ex", "g(2)\n")
    assert [%{message: "g(2)"}] = outcome(run!(repo, mode: :check), :first).findings
  end

  test "the base side reads its own files", %{repo: repo} do
    GitRepo.write(repo, "lib/a.ex", "f(:one)\n")
    config(repo, led: [source: ParseSource, policy: :ledger, tier: :hard])
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    GitRepo.write(repo, "lib/a.ex", "f(:two)\n")
    GitRepo.commit(repo, "feature")

    led = outcome(run!(repo, mode: :check, base: "main"), :led)
    assert Enum.map(led.new, & &1.message) == ["f(:two)"]
    assert Enum.map(led.resolved, & &1.message) == ["f(:one)"]
  end

  test "a rule with other paths lists its own", %{repo: repo} do
    GitRepo.write(repo, "lib/a.ex", "f(1)\n")
    GitRepo.write(repo, "test/b.exs", "g(2)\n")
    GitRepo.commit(repo, "files")

    config(repo,
      lib: [source: ParseSource, policy: :signal, paths: ["lib"]],
      both: [source: ParseSource, policy: :signal, paths: ["lib", "test"]]
    )

    report = run!(repo, mode: :check)
    assert Enum.map(outcome(report, :lib).findings, & &1.file) == ["lib/a.ex"]
    assert Enum.map(outcome(report, :both).findings, & &1.file) == ["lib/a.ex", "test/b.exs"]
  end

  test "a parse is held while a rule that has not run may ask for it, and not after", %{
    repo: repo
  } do
    GitRepo.write(repo, "lib/a.ex", "f(1)\n")
    GitRepo.write(repo, "other/b.txt", "x\n")
    GitRepo.commit(repo, "files")

    config(repo,
      one: [source: ParseSource, policy: :signal, paths: ["lib"]],
      before_two: [source: Probe, paths: ["other"]],
      two: [source: ParseSource, policy: :signal, paths: ["lib"]],
      after_two: [source: Probe, paths: ["other"]]
    )

    report = run!(repo, mode: :check)
    assert [%{message: "1"}] = outcome(report, :before_two).findings
    assert [%{message: "0"}] = outcome(report, :after_two).findings
  end

  test "a rule that runs alone holds nothing for later", %{repo: repo} do
    GitRepo.write(repo, "lib/a.ex", "f(1)\n")
    GitRepo.write(repo, "other/b.txt", "x\n")
    GitRepo.commit(repo, "files")

    config(repo,
      one: [source: ParseSource, policy: :signal, paths: ["lib"]],
      probe: [source: Probe, paths: ["other"]]
    )

    assert [%{message: "0"}] = outcome(run!(repo, mode: :check), :probe).findings
  end
end
