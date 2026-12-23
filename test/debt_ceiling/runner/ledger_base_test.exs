defmodule DebtCeiling.Runner.LedgerBaseTest do
  # The base side of ledger rules, run through `DebtCeiling.Runner.run/2`.
  use ExUnit.Case, async: true

  alias DebtCeiling.{Finding, Outcome, Report, Runner}
  alias DebtCeiling.Runner.LedgerBase
  alias DebtCeiling.Test.{GitRepo, StubSource}

  defmodule CompiledLedger do
    @moduledoc false
    @behaviour DebtCeiling.Source
    @impl true
    def id, do: :compiled_ledger
    @impl true
    def default_policy, do: :ledger
    @impl true
    def needs, do: :compiled
    @impl true
    def findings(_ctx, _opts) do
      send(self(), :compiled_called)
      {:ok, []}
    end
  end

  # Leaves a marker in the checkout it runs on and reports whether one was already there.
  defmodule CheckoutProbe do
    @moduledoc false
    @behaviour DebtCeiling.Source
    @impl true
    def id, do: :checkout_probe
    @impl true
    def default_policy, do: :ledger
    @impl true
    def findings(ctx, _opts) do
      marker = Path.join(ctx.root, "probe_marker")
      send(self(), {:probe, ctx.rule.name, ctx.root, File.exists?(marker)})
      File.write!(marker, "")
      {:ok, []}
    end
  end

  # Locks the base checkout it runs on, so that removing it fails.
  defmodule LockingSource do
    @moduledoc false
    @behaviour DebtCeiling.Source
    @impl true
    def id, do: :locking
    @impl true
    def default_policy, do: :ledger
    @impl true
    def findings(ctx, _opts) do
      if ctx.root =~ "/_build/debt_ceiling/worktrees/",
        do: GitRepo.git(ctx.root, ["worktree", "lock", ctx.root])

      {:ok, []}
    end
  end

  # Damages the base checkout it runs on: edits a tracked file or moves HEAD.
  defmodule Damaging do
    @moduledoc false
    @behaviour DebtCeiling.Source
    @impl true
    def id, do: :damaging
    @impl true
    def default_policy, do: :ledger
    @impl true
    def option_keys, do: [:damage]
    @impl true
    def findings(ctx, opts) do
      send(self(), {:damaging, ctx.root})

      if ctx.root =~ "/_build/debt_ceiling/worktrees/" do
        case opts[:damage] do
          :edit -> File.write!(Path.join(ctx.root, ".gitignore"), "edited\n")
          :move -> GitRepo.git(ctx.root, ["checkout", "-q", "--detach", "feature"])
        end
      end

      {:ok,
       [DebtCeiling.Finding.new(rule: ctx.rule.name, kind: :d, file: "lib/a.ex", message: "m")]}
    end
  end

  defmodule ScopedStub do
    @moduledoc false
    @behaviour DebtCeiling.Source
    @impl true
    def id, do: :scoped_stub
    @impl true
    def default_policy, do: :ledger
    @impl true
    def version, do: 2
    @impl true
    defdelegate findings(ctx, opts), to: StubSource
  end

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    GitRepo.write(repo, ".gitignore", "/_build/\n")
    %{repo: repo}
  end

  defp config(dir, rules, top \\ []) do
    rules =
      Enum.map(rules, fn {name, spec} ->
        {name, spec |> Keyword.put_new(:source, StubSource) |> Keyword.put_new(:policy, :ledger)}
      end)

    GitRepo.write(dir, ".debt_ceiling.exs", inspect(top ++ [rules: rules], limit: :infinity))
  end

  # `%{rule => [file]}` (one finding per file), or a rule mapped to anything else the stub takes.
  defp stub(dir, by_rule) do
    map =
      Map.new(by_rule, fn
        {rule, files} when is_list(files) -> {rule, Enum.map(files, &[file: &1])}
        {rule, other} -> {rule, other}
      end)

    GitRepo.write(dir, "stub_findings.exs", inspect(map, limit: :infinity))
  end

  # Commits `base` findings on main and `head` findings on a feature branch; returns main's sha.
  defp two_commits(repo, base, head, dir \\ nil) do
    dir = dir || repo
    stub(dir, base)
    sha = GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    stub(dir, head)
    GitRepo.write(repo, "feature.txt", "feature\n")
    GitRepo.commit(repo, "feature")
    sha
  end

  defp run!(root, opts) do
    assert {:ok, %Report{} = report} = Runner.run(root, opts)
    report
  end

  defp outcome(%Report{outcomes: outcomes}, rule), do: Enum.find(outcomes, &(&1.rule == rule))

  defp worktrees(root), do: Path.join(root, "_build/debt_ceiling/worktrees")

  defp cache_files(root),
    do: Path.wildcard(Path.join(root, "_build/debt_ceiling/cache/ledger/*.etf"))

  # The roots the stub ran on for `rule`, in call order; empties the mailbox of those messages.
  defp stub_roots(rule, acc \\ []) do
    receive do
      {StubSource, :findings, ^rule, root} -> stub_roots(rule, [root | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp files(findings), do: Enum.map(findings, & &1.file)

  # Whether `path` is a base checkout of `sha` for `root` (`sub` is the project's directory in it).
  defp checkout?(path, root, sha, sub \\ nil) do
    {top, expected_sub} = if sub, do: {Path.dirname(path), Path.basename(path)}, else: {path, nil}

    Path.dirname(top) == worktrees(root) and Path.basename(top) =~ ~r/\A#{sha}-\d+-\d+\z/ and
      expected_sub == sub
  end

  test "reports new and resolved findings against the base side and removes the checkout",
       %{repo: repo} do
    config(repo, led: [tier: :hard])

    base =
      two_commits(repo, %{led: ["lib/a.ex", "lib/b.ex"]}, %{led: ["lib/b.ex", "lib/c.ex"]})

    report = run!(repo, mode: :check, base: "main")

    assert %Outcome{status: :fail, total: 2, notes: ["1 new"], error: nil} =
             led = outcome(report, :led)

    assert files(led.new) == ["lib/c.ex"]
    assert files(led.resolved) == ["lib/a.ex"]
    assert report.notes == []
    assert Report.exit_status(report) == 1

    assert [^repo, checkout] = Enum.sort_by(stub_roots(:led), &(&1 != repo))
    assert checkout?(checkout, repo, base)
    assert File.ls!(worktrees(repo)) == []

    assert GitRepo.git(repo, ["worktree", "list", "--porcelain"]) =~ ~r/\Aworktree /
    refute GitRepo.git(repo, ["worktree", "list", "--porcelain"]) =~ ~r/\nworktree /
  end

  test "an advisory ledger rule with new findings passes", %{repo: repo} do
    config(repo, led: [])
    two_commits(repo, %{led: []}, %{led: ["lib/c.ex"]})

    for mode <- [:local, :check, :update] do
      assert %Outcome{status: :pass, tier: :advisory, notes: ["1 new"]} =
               outcome(run!(repo, mode: mode, base: "main"), :led)
    end
  end

  test "no findings on either side is a pass with nothing new", %{repo: repo} do
    config(repo, led: [tier: :hard])
    two_commits(repo, %{}, %{})

    assert %Outcome{status: :pass, new: [], resolved: [], notes: []} =
             outcome(run!(repo, base: "main"), :led)
  end

  test "a second run reads the base findings from the cache and skips the checkout",
       %{repo: repo} do
    config(repo, led: [tier: :hard])
    base = two_commits(repo, %{led: ["lib/a.ex"]}, %{led: ["lib/c.ex"]})

    first = outcome(run!(repo, base: "main"), :led)
    assert length(stub_roots(:led)) == 2
    tree = GitRepo.git(repo, ["rev-parse", "#{base}^{tree}"])
    assert [cache] = cache_files(repo)
    assert Path.basename(cache) =~ ~r/\A#{tree}-1-[0-9a-f]{64}\.etf\z/

    assert [%Finding{file: "lib/a.ex"}] =
             cache |> File.read!() |> :erlang.binary_to_term()

    # A checkout is now impossible, so the run below can only pass by not making one.
    File.rm_rf!(worktrees(repo))
    File.write!(worktrees(repo), "not a directory")

    second = outcome(run!(repo, base: "main"), :led)
    assert stub_roots(:led) == [repo]
    assert second == first
    assert %Outcome{status: :fail, error: nil} = second
    assert files(second.resolved) == ["lib/a.ex"]
  end

  # Each `mix debt_ceiling --base` is a fresh VM that has not loaded the project's modules, so the
  # atoms in a cached finding's scope (a module deleted on HEAD, say) do not exist when it is read.
  test "a second OS process reads the cache, scopes of modules gone from HEAD included",
       %{repo: repo} do
    GitRepo.write(repo, ".debt_ceiling.exs", """
    [rules: [led: [pattern: {:call, Process, :put}, policy: :ledger, tier: :hard]]]
    """)

    GitRepo.write(repo, "lib/keep.ex", """
    defmodule DcNeonProbe.Keep do
      def k, do: Process.put(:k, 1)
    end
    """)

    GitRepo.write(repo, "lib/legacy.ex", """
    defmodule DcNeonProbe.LegacyGone do
      def dc_neon_gone_fun, do: Process.put(:g, 1)
    end
    """)

    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    File.rm!(Path.join(repo, "lib/legacy.ex"))
    GitRepo.commit(repo, "delete the legacy module")

    script = """
    [root] = System.argv()
    {:ok, report} = DebtCeiling.Runner.run(root, base: "main")
    [o] = report.outcomes
    IO.puts(inspect({o.status, o.error, Enum.map(o.resolved, & &1.scope)}))
    """

    run = fn ->
      System.cmd(
        System.find_executable("elixir"),
        ["-pa", Application.app_dir(:debt_ceiling, "ebin"), "-e", script, "--", repo],
        stderr_to_stdout: true
      )
    end

    expected = "{:pass, nil, [{DcNeonProbe.LegacyGone, :dc_neon_gone_fun, 0}]}\n"
    assert run.() == {expected, 0}
    assert [_cache] = cache_files(repo)

    # A checkout is now impossible, so the second process can only pass by reading the cache.
    File.rm_rf!(worktrees(repo))
    File.write!(worktrees(repo), "not a directory")
    assert run.() == {expected, 0}
  end

  test "a cache write deletes cache files older than 30 days and keeps newer ones", %{repo: repo} do
    config(repo, led: [tier: :hard])
    two_commits(repo, %{led: ["lib/a.ex"]}, %{led: ["lib/a.ex"]})
    shared = Path.join(repo, "_build/debt_ceiling/cache")
    dir = Path.join(shared, "ledger")
    File.mkdir_p!(dir)
    now = System.os_time(:second)

    for {name, age_days} <- [{"old.etf", 31}, {".old.etf.1.tmp", 31}, {"recent.etf", 29}] do
      File.write!(Path.join(dir, name), "x")
      File.touch!(Path.join(dir, name), now - age_days * 86_400)
    end

    # Another consumer's file in the shared cache dir is not the ledger's to prune.
    File.write!(Path.join(shared, "other.etf"), "x")
    File.touch!(Path.join(shared, "other.etf"), now - 31 * 86_400)

    run!(repo, base: "main")

    names = dir |> File.ls!() |> Enum.sort()
    refute "old.etf" in names
    refute ".old.etf.1.tmp" in names
    assert "recent.etf" in names
    assert length(cache_files(repo)) == 2
    assert File.exists?(Path.join(shared, "other.etf"))
  end

  test "an unreadable cache file is ignored and rewritten", %{repo: repo} do
    config(repo, led: [tier: :hard])
    two_commits(repo, %{led: ["lib/a.ex"]}, %{led: ["lib/a.ex"]})
    run!(repo, base: "main")
    [cache] = cache_files(repo)
    _ = stub_roots(:led)

    finding = Finding.new(rule: :led, kind: :stub, file: "lib/a.ex", message: "m")

    for junk <- [
          "not etf",
          "",
          :erlang.term_to_binary(:not_a_list),
          :erlang.term_to_binary([:x]),
          :erlang.term_to_binary([finding | :x]),
          :erlang.term_to_binary([Map.delete(finding, :line)]),
          :erlang.term_to_binary([Map.put(finding, :extra, 1)])
        ] do
      File.write!(cache, junk)

      assert %Outcome{status: :pass, new: [], resolved: []} =
               outcome(run!(repo, base: "main"), :led)

      assert length(stub_roots(:led)) == 2
      assert [%Finding{file: "lib/a.ex"}] = cache |> File.read!() |> :erlang.binary_to_term()
    end

    assert cache_files(repo) == [cache]
    assert File.ls!(Path.dirname(cache)) == [Path.basename(cache)]
  end

  test "the cache key changes with the rule, the source version and the top-level config",
       %{repo: repo} do
    two_commits(repo, %{led: ["lib/a.ex"]}, %{led: ["lib/a.ex"]})
    # A configured path must exist at HEAD.
    File.mkdir_p!(Path.join(repo, "src"))

    for {rules, top} <- [
          {[led: []], []},
          {[led: [tier: :reviewed]], []},
          {[led: [tier: :reviewed]], [exclude: ["lib/x"]]},
          {[led: [tier: :reviewed]], [exclude: ["lib/x"], paths: ["src"]]},
          {[led: [tier: :reviewed, source: ScopedStub]], [exclude: ["lib/x"], paths: ["src"]]},
          {[led: [tier: :reviewed, source: ScopedStub]],
           [exclude: ["lib/x"], paths: ["src"], debt_tags: [{Foo, reason: "a"}]]},
          {[led: [tier: :reviewed, source: ScopedStub]],
           [exclude: ["lib/x"], paths: ["src"], debt_tags: [{Foo, reason: "b"}]]}
        ] do
      config(repo, rules, top)
      run!(repo, base: "main")
      assert length(stub_roots(:led)) == 2
    end

    assert length(cache_files(repo)) == 7
    assert Enum.count(cache_files(repo), &(Path.basename(&1) =~ ~r/\A[0-9a-f]{40}-2-/)) == 3
  end

  test "the cache name changes with the package version" do
    rule = DebtCeiling.Rule.new(name: :led, source: StubSource, policy: :ledger, tier: :advisory)
    config = %DebtCeiling.Config{root: "/a", rules: [rule]}
    name = &LedgerBase.cache_name("t", 1, rule, &1, &2)

    assert name.(config, "0.1.0") == name.(%{config | root: "/b", raw: [x: 1]}, "0.1.0")
    assert name.(config, "0.1.0") != name.(config, "0.1.1")
    assert name.(config, "0.1.0") != name.(%{config | strict: true}, "0.1.0")
    assert name.(config, "0.1.0") != name.(%{config | deadlines: [on_due: :fail]}, "0.1.0")
    assert name.(config, "0.1.0") =~ ~r/\At-1-[0-9a-f]{64}\.etf\z/
  end

  test "the cache name is stable across loads of a config with dated debt tags" do
    %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})

    File.write!(
      Path.join(dir, ".debt_ceiling.exs"),
      ~s([debt_tags: [{HTTPoison, reason: "use Req", until: ~D[2027-06-30], on_due: :fail}, ) <>
        ~s({{Jason, :decode!, 1}, reason: "r", until: ~D[2027-01-01]}], ) <>
        ~s(rules: [led: [source: DebtCeiling.Test.StubSource, policy: :ledger]]])
    )

    {:ok, first} = DebtCeiling.Config.load(dir)
    {:ok, second} = DebtCeiling.Config.load(dir)
    assert [%DebtCeiling.Tags.Tag{until: ~D[2027-06-30]}, _] = first.debt_tags
    [rule] = first.rules

    assert LedgerBase.cache_name("t", 1, rule, first) ==
             LedgerBase.cache_name("t", 1, hd(second.rules), second)

    changed = %{first | debt_tags: [%{hd(first.debt_tags) | until: ~D[2027-07-01]}]}

    refute LedgerBase.cache_name("t", 1, rule, first) ==
             LedgerBase.cache_name("t", 1, rule, changed)
  end

  test "the cache name holds the package's own version by default" do
    rule = DebtCeiling.Rule.new(name: :led, source: StubSource, policy: :ledger, tier: :advisory)
    config = %DebtCeiling.Config{root: "/a", rules: [rule]}
    version = Mix.Project.config()[:version]
    assert is_binary(version)

    assert LedgerBase.cache_name("t", 1, rule, config) ==
             LedgerBase.cache_name("t", 1, rule, config, version)

    refute LedgerBase.cache_name("t", 1, rule, config) ==
             LedgerBase.cache_name("t", 1, rule, config, nil)
  end

  test "a base side whose source fails fails the rule at its tier and is not cached",
       %{repo: repo} do
    config(repo, hard: [tier: :hard], rev: [tier: :reviewed], adv: [tier: :advisory])
    broken = {:error, "base broke"}

    base =
      two_commits(
        repo,
        %{hard: broken, rev: broken, adv: broken},
        %{hard: ["lib/a.ex"], rev: ["lib/a.ex"], adv: ["lib/a.ex"]}
      )

    report = run!(repo, base: "main")

    for {rule, status} <- [hard: :fail, rev: :review, adv: :review] do
      assert %Outcome{status: ^status, error: error} = outcome(report, rule)

      assert error ==
               "the source failed on the base side at #{String.slice(base, 0, 12)}: base broke"
    end

    assert cache_files(repo) == []
    assert File.ls!(worktrees(repo)) == []
  end

  test "a base side whose findings file raises fails the rule", %{repo: repo} do
    config(repo, led: [tier: :hard])
    GitRepo.write(repo, "stub_findings.exs", ~s(raise "boom"))
    GitRepo.commit(repo, "main")
    GitRepo.branch(repo, "feature")
    stub(repo, %{led: []})
    GitRepo.commit(repo, "feature")

    assert %Outcome{status: :fail, error: error} = outcome(run!(repo, base: "main"), :led)
    assert error =~ "the source failed on the base side at "
    assert error =~ "DebtCeiling.Test.StubSource.findings/2 raised: boom"
    assert File.ls!(worktrees(repo)) == []
  end

  test "a checkout that cannot be made fails every ledger rule at its tier", %{repo: repo} do
    config(repo, hard: [tier: :hard], adv: [], ceil: [policy: :ceiling])
    base = two_commits(repo, %{hard: ["lib/a.ex"]}, %{hard: ["lib/a.ex"]})
    File.mkdir_p!(Path.dirname(worktrees(repo)))
    File.write!(worktrees(repo), "not a directory")

    report = run!(repo, base: "main")

    for {rule, status} <- [hard: :fail, adv: :review] do
      assert %Outcome{status: ^status, error: error} = outcome(report, rule)

      assert error =~
               "could not check out the base side at #{String.slice(base, 0, 12)}: could not create _build/debt_ceiling/worktrees: "
    end

    assert %Outcome{status: :pass, error: nil} = outcome(report, :ceil)
  end

  test "findings from a checkout damaged while the sources ran are used but not cached",
       %{repo: repo} do
    two_commits(repo, %{}, %{})

    for damage <- [:edit, :move] do
      config(repo, led: [source: Damaging, damage: damage])
      base = GitRepo.git(repo, ["rev-parse", "main"])

      for _ <- 1..2 do
        report = run!(repo, base: "main")
        assert %Outcome{new: [], resolved: [], error: nil} = outcome(report, :led)

        # The base commit has no config of its own, hence the other note.
        assert [_no_base_config, note] = report.notes

        assert note ==
                 "the base checkout at #{String.slice(base, 0, 12)} changed while the sources ran; its findings were not cached"

        assert_received {:damaging, ^repo}
        assert_received {:damaging, checkout}
        assert checkout?(checkout, repo, base)
      end

      assert cache_files(repo) == []
    end
  end

  test "several ledger rules share one checkout", %{repo: repo} do
    config(repo, one: [source: CheckoutProbe], two: [source: CheckoutProbe])
    base = two_commits(repo, %{}, %{})

    run!(repo, base: "main")

    seen =
      for _ <- 1..4 do
        assert_received {:probe, _rule, root, seen}
        {root, seen}
      end

    assert [{checkout, _}, {checkout, _}] = base_calls = Enum.reject(seen, &(elem(&1, 0) == repo))
    assert checkout?(checkout, repo, base)
    assert base_calls |> Enum.map(&elem(&1, 1)) |> Enum.sort() == [false, true]
  end

  # `two` has the same definition as `one`; only the name tells their cache files apart.
  test "only the rules that miss the cache are run on the checkout", %{repo: repo} do
    config(repo, one: [])
    two_commits(repo, %{one: ["lib/a.ex"], two: ["lib/b.ex"]}, %{})
    run!(repo, base: "main")
    _ = stub_roots(:one)

    config(repo, one: [], two: [])
    report = run!(repo, base: "main")

    assert stub_roots(:one) == [repo]
    assert length(stub_roots(:two)) == 2
    assert files(outcome(report, :one).resolved) == ["lib/a.ex"]
    assert files(outcome(report, :two).resolved) == ["lib/b.ex"]
  end

  test "a checkout that cannot be removed is a report note", %{repo: repo} do
    config(repo, led: [source: LockingSource])
    base = two_commits(repo, %{}, %{})

    report = run!(repo, base: "main")

    assert %Outcome{status: :pass, error: nil} = outcome(report, :led)
    assert [note] = report.notes
    assert note =~ "could not remove the base worktree _build/debt_ceiling/worktrees/#{base}-"
  end

  test "a project in a subdirectory runs its base side in its own directory of the checkout",
       %{repo: repo} do
    project = Path.join(repo, "sub")
    File.mkdir_p!(Path.join(project, "lib"))
    config(project, led: [tier: :hard])
    # The repository's top level has its own findings, which must not be read.
    stub(repo, %{led: ["lib/top.ex"]})

    base =
      two_commits(
        repo,
        %{led: ["lib/a.ex", "lib/b.ex"]},
        %{led: ["lib/b.ex", "lib/c.ex"]},
        project
      )

    report = run!(project, base: "main")

    assert %Outcome{status: :fail} = led = outcome(report, :led)
    assert files(led.new) == ["lib/c.ex"]
    assert files(led.resolved) == ["lib/a.ex"]

    assert [^project, checkout] = Enum.sort_by(stub_roots(:led), &(&1 != project))
    assert checkout?(checkout, project, base, "sub")

    assert File.ls!(worktrees(project)) == []
  end

  test "the base side sees HEAD's config and the whole project; scope applies to both sides",
       %{repo: repo} do
    config(repo, led: [source: ScopedStub, scope: :changed, tier: :hard])
    GitRepo.write(repo, "lib/a.ex", "a\n")

    two_commits(
      repo,
      %{led: ["lib/a.ex", "lib/b.ex"], other: :changed_files},
      %{led: ["lib/b.ex"], other: :changed_files}
    )

    GitRepo.write(repo, "lib/a.ex", "changed\n")
    GitRepo.commit(repo, "change a")
    # HEAD's config, not main's (which has no `other` rule), defines the rules on the base side.
    config(repo, led: [source: ScopedStub, scope: :changed, tier: :hard], other: [])
    GitRepo.commit(repo, "add a rule")

    report = run!(repo, base: "main")

    led = outcome(report, :led)
    assert files(led.resolved) == ["lib/a.ex"]
    assert led.new == []
    assert files(led.findings) == []

    # `other` yields one finding per changed file: HEAD sees them, the base side none.
    other = outcome(report, :other)

    assert files(other.new) == [
             ".debt_ceiling.exs",
             "feature.txt",
             "lib/a.ex",
             "stub_findings.exs"
           ]
  end

  test "compiled ledger sources are refused at their tier, with or without a base",
       %{repo: repo} do
    config(repo, chard: [source: CompiledLedger, tier: :hard], cadv: [source: CompiledLedger])
    two_commits(repo, %{}, %{})

    for opts <- [[], [base: "main"]] do
      report = run!(repo, opts)

      for {rule, status} <- [chard: :fail, cadv: :review] do
        assert %Outcome{status: ^status, error: error, findings: []} = outcome(report, rule)

        assert error ==
                 "#{rule}: compiled ledger sources are not supported: a source that needs compiled code has no ledger"
      end
    end

    refute_received :compiled_called
    refute File.exists?(worktrees(repo))
  end

  test "without a base no checkout is made", %{repo: repo} do
    config(repo, led: [])
    two_commits(repo, %{led: ["lib/a.ex"]}, %{led: ["lib/a.ex"]})

    assert %Outcome{notes: ["no base to compare with: run with --base REF"]} =
             outcome(run!(repo, []), :led)

    assert stub_roots(:led) == [repo]
    refute File.exists?(worktrees(repo))
  end
end
