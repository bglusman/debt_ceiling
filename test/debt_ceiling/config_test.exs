defmodule DebtCeiling.ConfigTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{
    Config,
    Rule,
    TestBadSource,
    TestLedgerSource,
    TestPoliciesSource,
    TestSource
  }

  setup {DebtCeiling.Test.TmpDir, :unique}

  test "load/1 returns :not_found without a file", %{tmp_dir: dir} do
    assert Config.load(dir) == {:error, :not_found}
  end

  test "load/1 reads .debt_ceiling.exs", %{tmp_dir: dir} do
    File.write!(Path.join(dir, ".debt_ceiling.exs"), "[paths: [\"src\"], exclude: [\"src/x\"]]")

    assert {:ok, %Config{paths: ["src"], exclude: ["src/x"], root: ^dir, default_paths?: false}} =
             Config.load(dir)
  end

  test "defaults paths to lib", %{tmp_dir: dir} do
    assert {:ok, %Config{paths: ["lib"], default_paths?: true}} = Config.from_keyword([], dir)
  end

  test "defaults paths to apps/*/lib in an umbrella", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "apps/a/lib"))
    File.mkdir_p!(Path.join(dir, "apps/b/lib"))
    File.mkdir_p!(Path.join(dir, "apps/c"))
    assert {:ok, %Config{paths: ["apps/a/lib", "apps/b/lib"]}} = Config.from_keyword([], dir)
  end

  test "an unknown top-level key is an error naming the known keys", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([unknwon: 1], dir)
    assert msg =~ "unknwon"
    assert msg =~ "paths"
  end

  test "a key given twice is an error, in the config or in a rule", %{tmp_dir: dir} do
    assert Config.from_keyword([paths: ["lib"], paths: ["web"]], dir) ==
             {:error, "duplicate key :paths in config"}

    for spec <- [
          [source: TestSource, tier: :advisory, tier: :hard],
          [source: TestSource, paths: ["lib"], paths: ["web"]],
          [source: TestSource, source: TestSource],
          [source: TestLedgerSource, scope: :all, scope: :changed]
        ] do
      assert {:error, msg} = Config.from_keyword([rules: [proc_dict: spec]], dir)
      assert msg =~ "duplicate key", msg
      assert msg =~ "in rule :proc_dict", msg
      refute msg =~ "unknown key", msg
    end

    assert Config.from_keyword(
             [rules: [proc_dict: [source: TestSource, tier: :advisory, tier: :hard]]],
             dir
           ) == {:error, "duplicate key :tier in rule :proc_dict"}
  end

  test "an unknown rule key is an error naming the rule and the known keys", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([rules: [r1: [source: TestSource, bogus: 1]]], dir)
    assert msg =~ "r1"
    assert msg =~ "bogus"
    assert msg =~ "policy"
    assert msg =~ "pattern"
  end

  test "an unknown pack is an error", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([packs: [:nope]], dir)
    assert msg =~ "nope"
    assert msg =~ "known packs"
  end

  test "a rule's tier defaults by policy", %{tmp_dir: dir} do
    rules = [
      a: [source: TestSource, pattern: "x"],
      b: [source: TestLedgerSource],
      c: [source: TestLedgerSource, tier: :reviewed]
    ]

    assert {:ok, %Config{rules: [a, b, c]}} = Config.from_keyword([rules: rules], dir)
    assert {a.policy, a.tier} == {:ceiling, :hard}
    assert {b.policy, b.tier} == {:ledger, :advisory}
    assert c.tier == :reviewed
  end

  test "a rule with pattern: and no source resolves to the pattern source", %{tmp_dir: dir} do
    spec = [pattern: {:call, Application, :get_env}]
    assert {:ok, %Config{rules: [r]}} = Config.from_keyword([rules: [r: spec]], dir)
    assert r.source == DebtCeiling.Sources.Pattern
    assert r.policy == :ceiling
    assert r.opts == spec

    assert {:error, msg} = Config.from_keyword([rules: [r: [pattern: "x"]]], dir)
    assert msg =~ "rule :r" and msg =~ ~s("x")
  end

  test "source: :regex resolves to the regex source", %{tmp_dir: dir} do
    assert {:ok, %Config{rules: [r]}} =
             Config.from_keyword([rules: [r: [source: :regex, regex: "TODO"]]], dir)

    assert r.source == DebtCeiling.Sources.Regex
    assert r.policy == :ceiling
    assert %Regex{} = r.opts[:regex]

    assert {:error, msg} = Config.from_keyword([rules: [r: [source: :regex, regex: "a("]]], dir)
    assert msg =~ "rule :r" and msg =~ "a("
  end

  test "an unavailable source module is an error naming it", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([rules: [r: [source: Nope.Missing]]], dir)
    assert msg =~ "Nope.Missing"
  end

  test "validate_opts replaces the rule's opts and its error names the rule", %{tmp_dir: dir} do
    assert {:ok, %Config{rules: [r]}} =
             Config.from_keyword(
               [rules: [r: [source: TestSource, pattern: "x", message: "m"]]],
               dir
             )

    assert r.opts[:normalised] == true
    assert r.opts[:message] == "m"

    assert {:error, msg} = Config.from_keyword([rules: [r: [source: TestSource, flag: 1]]], dir)
    assert msg =~ "r" and msg =~ "flag must be a boolean"
  end

  test "paths and exclude on a rule are kept apart from opts", %{tmp_dir: dir} do
    spec = [source: TestSource, paths: ["lib/a"], exclude: ["lib/a/b"]]
    assert {:ok, %Config{rules: [r]}} = Config.from_keyword([rules: [r: spec]], dir)
    assert r.paths == ["lib/a"]
    assert r.exclude == ["lib/a/b"]
    refute Keyword.has_key?(r.opts, :paths)
  end

  test "a regex rule's digest is stable across loads and follows the regex", %{tmp_dir: dir} do
    digest = fn regex ->
      spec = [rules: [r: [source: :regex, regex: regex]]]
      assert {:ok, %Config{rules: [%Rule{digest: d}]}} = Config.from_keyword(spec, dir)
      d
    end

    assert digest.("TODO") == digest.("TODO")
    assert digest.("TODO") != digest.("FIXME")
  end

  test "a sigil regex in the config file gives a digest that is stable across loads", %{
    tmp_dir: dir
  } do
    digest = fn sigil ->
      File.write!(
        Path.join(dir, ".debt_ceiling.exs"),
        "[rules: [r: [source: :regex, regex: #{sigil}]]]"
      )

      assert {:ok, %Config{rules: [%Rule{digest: d}]}} = Config.load(dir)
      d
    end

    assert digest.("~r/TODO/i") == digest.("~r/TODO/i")
    assert digest.("~r/TODO/i") != digest.("~r/TODO/")
  end

  test "digest changes when an option changes and not when key order changes", %{tmp_dir: dir} do
    digest = fn spec ->
      {:ok, %Config{rules: [r]}} = Config.from_keyword([rules: [r: spec]], dir)
      assert %Rule{digest: d} = r
      d
    end

    base = digest.(source: TestSource, pattern: "x", message: "m")
    assert base == digest.(message: "m", pattern: "x", source: TestSource)
    assert base != digest.(source: TestSource, pattern: "y", message: "m")
    assert String.length(base) == 64
  end

  test "a config file that raises is an error with the message", %{tmp_dir: dir} do
    File.write!(Path.join(dir, ".debt_ceiling.exs"), ~s|raise "boom"|)
    assert {:error, msg} = Config.load(dir)
    assert msg =~ "boom"
  end

  test "a config file that does not return a keyword list is an error", %{tmp_dir: dir} do
    File.write!(Path.join(dir, ".debt_ceiling.exs"), "42")
    assert {:error, msg} = Config.load(dir)
    assert msg =~ "keyword list"
  end

  describe "eval_string/2" do
    test "returns the keyword list" do
      assert Config.eval_string("[paths: [\"src\"]]", "x.exs") == {:ok, [paths: ["src"]]}
    end

    test "names the file in its errors, by base name" do
      assert Config.eval_string("42", "/a/b/.debt_ceiling.exs (base)") ==
               {:error, ".debt_ceiling.exs (base) must return a keyword list, got: 42"}

      assert Config.eval_string(~s|raise "boom"|, "c.exs") ==
               {:error, "c.exs failed to load: boom"}

      assert {:error, "c.exs failed to load: " <> syntax} = Config.eval_string("[a: ", "c.exs")
      assert syntax =~ "c.exs"
    end

    test "a throw or an exit is an error, not a crash" do
      assert Config.eval_string("throw(:up)", "c.exs") ==
               {:error, "c.exs failed to load: ** (throw) :up"}

      assert Config.eval_string("exit(:bye)", "c.exs") ==
               {:error, "c.exs failed to load: ** (exit) :bye"}
    end
  end

  test "a config file that throws is an error, not a crash", %{tmp_dir: dir} do
    File.write!(Path.join(dir, ".debt_ceiling.exs"), "throw(:up)")
    assert Config.load(dir) == {:error, ".debt_ceiling.exs failed to load: ** (throw) :up"}
  end

  test "policies/0 limits the rule's policy; anything but a list of policies is an error", %{
    tmp_dir: dir
  } do
    load = fn returned, policy ->
      Process.put(TestPoliciesSource, returned)
      rule = [source: TestPoliciesSource, policy: policy]
      Config.from_keyword([rules: [r: rule]], dir)
    end

    assert {:ok, _} = load.([:ceiling, :signal], :signal)

    assert load.([:ceiling, :signal], :ledger) ==
             {:error,
              "rule :r: DebtCeiling.TestPoliciesSource supports only policy :ceiling or :signal, " <>
                "got: :ledger"}

    for bad <- [nil, :ceiling, [], [:ceiling | :signal], [:nope], ["ceiling"], %{}] do
      assert load.(bad, :ceiling) ==
               {:error,
                "rule :r: DebtCeiling.TestPoliciesSource.policies/0 returned #{inspect(bad)}; " <>
                  "expected a non-empty list of [:ceiling, :ledger, :signal]"}
    end
  end

  test "a validate_opts/1 with an unexpected return is an error, not a crash", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([rules: [r: [source: TestBadSource]]], dir)
    assert msg =~ "r"
    assert msg =~ "TestBadSource.validate_opts/1 returned :oops"
    assert msg =~ "expected {:ok, opts} or {:error, message}"
  end

  describe "a source's config-time callbacks" do
    defp with_callback(callback, action, dir) do
      for callback <- [:default_policy, :option_keys, :policies, :validate_opts, :needs, :version],
          do: Process.delete({DebtCeiling.TestCallbackSource, callback})

      Process.put({DebtCeiling.TestCallbackSource, callback}, action)
      Config.from_keyword([rules: [r: [source: DebtCeiling.TestCallbackSource]]], dir)
    end

    test "that raise, throw or exit are an error naming the module, never a crash", %{
      tmp_dir: dir
    } do
      for callback <- [:default_policy, :option_keys, :policies, :validate_opts, :needs, :version],
          action <- [:raise, :throw, :exit] do
        assert {:error, message} = with_callback(callback, action, dir)

        assert message =~ "rule :r: DebtCeiling.TestCallbackSource.#{callback}/",
               "#{callback} #{action}: #{message}"

        assert message =~ ~r/(raised|failed)/, message
      end
    end

    test "that return junk are an error naming the module and what was expected", %{tmp_dir: dir} do
      for {callback, junk, expected} <- [
            {:option_keys, :bad, "a list of atoms"},
            {:option_keys, ["pattern"], "a list of atoms"},
            {:option_keys, [:a | :b], "a list of atoms"},
            {:default_policy, :nope, "one of [:ceiling, :ledger, :signal]"},
            {:default_policy, "ceiling", "one of [:ceiling, :ledger, :signal]"},
            {:needs, :both, "one of [:source, :compiled]"},
            {:version, 0, "a positive integer"},
            {:version, "1", "a positive integer"}
          ] do
        assert {:error, message} = with_callback(callback, {:return, junk}, dir)

        assert message ==
                 "rule :r: DebtCeiling.TestCallbackSource.#{callback}/0 returned #{inspect(junk)}; " <>
                   "expected #{expected}",
               message
      end
    end

    test "that work are used", %{tmp_dir: dir} do
      assert {:ok, %Config{rules: [%Rule{policy: :ceiling}]}} =
               with_callback(:option_keys, {:return, [:x]}, dir)
    end
  end

  test "a module that implements no source is said so, not asked for a policy", %{tmp_dir: dir} do
    assert {:error, message} = Config.from_keyword([rules: [x: [source: String]]], dir)

    assert message ==
             "rule :x: String is not a source: it does not implement DebtCeiling.Source (it has no findings/2)"
  end

  test "a rule set to false is dropped", %{tmp_dir: dir} do
    rules = [keep: [source: TestSource], gone: false]
    assert {:ok, %Config{rules: [%Rule{name: :keep}]}} = Config.from_keyword([rules: rules], dir)
  end

  test "an apps/ dir without apps/*/lib falls back to lib", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "apps/a"))
    assert {:ok, %Config{paths: ["lib"]}} = Config.from_keyword([], dir)
  end

  describe "the umbrella's directory of apps" do
    setup %{tmp_dir: dir} do
      for app <- ["a", "b"], do: File.mkdir_p!(Path.join(dir, "services/#{app}/lib"))
      File.mkdir_p!(Path.join(dir, "apps/z/lib"))
      :ok
    end

    test "is the apps_path of mix.exs, not apps", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mix.exs"),
        ~s(defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: "./services/"]\nend\n)
      )

      assert {:ok, %Config{paths: ["services/a/lib", "services/b/lib"], default_paths?: true}} =
               Config.from_keyword([], dir)

      assert {:ok, %Config{paths: ["lib"], default_paths?: false}} =
               Config.from_keyword([paths: ["lib"]], dir)
    end

    test "is apps only where there is no mix.exs to say", %{tmp_dir: dir} do
      assert {:ok, %Config{paths: ["apps/z/lib"]}} = Config.from_keyword([], dir)
    end

    # An `apps/` directory with a `lib` in it does not make a project an umbrella: `lib` would be
    # dropped from every rule, and what is in it would count as nothing.
    test "a project that is not an umbrella has lib, whatever apps/ holds", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "mix.exs"),
        "defmodule M do\n  use Mix.Project\n  def project, do: []\nend\n"
      )

      assert {:ok, %Config{paths: ["lib"], default_paths?: true}} = Config.from_keyword([], dir)
    end

    test "a mix.exs that is not Elixir cannot be judged", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule M do\n  def project, do: [\n")

      assert {:error, message} = Config.from_keyword([], dir)
      assert message =~ "mix.exs cannot be read"
      assert {:ok, %Config{paths: ["lib"]}} = Config.from_keyword([paths: ["lib"]], dir)
    end

    test "that mix.exs computes is an error naming the remedy, unless paths: are given", %{
      tmp_dir: dir
    } do
      File.write!(
        Path.join(dir, "mix.exs"),
        "defmodule M do\n  use Mix.Project\n  def project, do: [apps_path: dir()]\nend\n"
      )

      assert {:error, message} = Config.from_keyword([], dir)
      assert message =~ "mix.exs sets apps_path: to something other than a string"
      assert message =~ "set paths: in .debt_ceiling.exs"

      assert {:ok, %Config{paths: ["lib"]}} = Config.from_keyword([paths: ["lib"]], dir)
    end
  end

  test "an unreadable apps/ dir does not raise", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "apps"), "not a directory")
    assert {:ok, %Config{paths: ["lib"]}} = Config.from_keyword([], dir)
  end

  test "a malformed exclude glob is a config error", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([exclude: ["lib/{a.ex"]], dir)
    assert msg =~ "lib/{a.ex"

    assert {:error, msg} =
             Config.from_keyword(
               [rules: [r: [source: TestSource, exclude: ["lib/[ab.ex"]]]],
               dir
             )

    assert msg =~ "lib/[ab.ex"
    assert msg =~ ":r"
  end

  test "an exclude glob with an invalid character class is a config error", %{tmp_dir: dir} do
    assert {:error, msg} = Config.from_keyword([exclude: ["lib/[z-a].ex"]], dir)
    assert msg =~ "lib/[z-a].ex"
  end

  describe "paths and excludes stay inside the project" do
    test "an absolute path or a .. segment in paths: or exclude: is an error naming it", %{
      tmp_dir: dir
    } do
      for entry <- ["/etc", "../outside", "lib/../../x", "lib/..", "..", "/"] do
        assert {:error, msg} = Config.from_keyword([paths: [entry]], dir)
        assert msg =~ "paths: #{inspect(entry)}", msg

        assert {:error, msg} = Config.from_keyword([exclude: [entry]], dir)
        assert msg =~ "exclude: #{inspect(entry)}", msg

        for key <- [:paths, :exclude] do
          rules = [r: [{:source, TestSource}, {key, [entry]}]]
          assert {:error, msg} = Config.from_keyword([rules: rules], dir)
          assert msg =~ "rule :r: #{key}: #{inspect(entry)}", msg
        end
      end
    end

    test "the error says what is wrong", %{tmp_dir: dir} do
      assert Config.from_keyword([paths: ["/etc"]], dir) ==
               {:error,
                ~s(config: paths: "/etc" is absolute; paths are relative to the project root)}

      assert Config.from_keyword([exclude: ["**/../x"]], dir) ==
               {:error,
                ~s(config: exclude: "**/../x" has a .. segment; paths stay inside the project root)}
    end

    test "names that only contain dots, and ./ prefixes, are accepted", %{tmp_dir: dir} do
      assert {:ok, %Config{paths: ["./lib", "lib/..x", "a..b"]}} =
               Config.from_keyword([paths: ["./lib", "lib/..x", "a..b"]], dir)
    end
  end

  describe "rule names" do
    test "a name that could leave .debt_ceiling/ or is not a plain file name is an error", %{
      tmp_dir: dir
    } do
      for name <- [:"../../escaped", :"a/b", :"a\\b", :".hidden", :., :.., :"", :"a b", :"-x", :é] do
        assert {:error, msg} = Config.from_keyword([rules: [{name, [source: TestSource]}]], dir),
               "expected #{inspect(name)} to be refused"

        assert msg =~ "rule #{inspect(name)}"
        assert msg =~ "letters, digits"
      end
    end

    test "plain names are accepted", %{tmp_dir: dir} do
      for name <- [:a, :config_reads, :"a.b-c", :_x, :A1, :"1st"] do
        assert {:ok, %Config{rules: [%Rule{name: ^name}]}} =
                 Config.from_keyword([rules: [{name, [source: TestSource]}]], dir)
      end
    end

    test "a duplicate rule name is an error naming the rule", %{tmp_dir: dir} do
      rules = [a: [source: TestSource], b: [source: TestSource], a: false]
      assert {:error, msg} = Config.from_keyword([rules: rules], dir)
      assert msg =~ "rule :a is defined more than once"
    end

    test "names that differ only in case are an error naming both", %{tmp_dir: dir} do
      rules = [
        alpha: [source: TestSource],
        beta: [source: TestSource],
        Alpha: [source: TestSource]
      ]

      assert Config.from_keyword([rules: rules], dir) ==
               {:error,
                "rules :alpha and :Alpha differ only in case; their baseline files would be " <>
                  "the same file on a case-insensitive file system"}
    end

    test "a disabled rule does not collide in case", %{tmp_dir: dir} do
      rules = [alpha: [source: TestSource], Alpha: false]

      assert {:ok, %Config{rules: [%Rule{name: :alpha}]}} =
               Config.from_keyword([rules: rules], dir)
    end
  end

  describe "policy options" do
    test "a ledger rule takes scope: and count_changed: without the source declaring them", %{
      tmp_dir: dir
    } do
      spec = [source: TestLedgerSource, scope: :changed, count_changed: true]
      assert {:ok, %Config{rules: [r]}} = Config.from_keyword([rules: [r: spec]], dir)
      assert r.opts[:scope] == :changed
      assert r.opts[:count_changed] == true

      spec = [source: TestLedgerSource, scope: :all]

      assert {:ok, %Config{rules: [%Rule{opts: [scope: :all]}]}} =
               Config.from_keyword([rules: [r: spec]], dir)
    end

    test "the digest follows the policy options", %{tmp_dir: dir} do
      {:ok, %Config{rules: [all]}} =
        Config.from_keyword([rules: [r: [source: TestLedgerSource, scope: :all]]], dir)

      {:ok, %Config{rules: [changed]}} =
        Config.from_keyword([rules: [r: [source: TestLedgerSource, scope: :changed]]], dir)

      refute all.digest == changed.digest
    end

    test "a bad scope: or count_changed: value is an error naming the rule", %{tmp_dir: dir} do
      assert {:error, msg} =
               Config.from_keyword([rules: [r: [source: TestLedgerSource, scope: :some]]], dir)

      assert msg == "rule :r: scope must be :all or :changed, got: :some"

      assert {:error, msg} =
               Config.from_keyword(
                 [rules: [r: [source: TestLedgerSource, count_changed: "yes"]]],
                 dir
               )

      assert msg == ~s(rule :r: count_changed must be a boolean, got: "yes")
    end

    test "a ledger option on another policy's rule is an error saying so", %{tmp_dir: dir} do
      assert {:error, msg} =
               Config.from_keyword([rules: [r: [source: TestSource, scope: :changed]]], dir)

      assert msg == "rule :r: scope applies to ledger rules only; this rule's policy is :ceiling"

      spec = [source: TestLedgerSource, policy: :signal, count_changed: true]
      assert {:error, msg} = Config.from_keyword([rules: [r: spec]], dir)
      assert msg =~ "count_changed applies to ledger rules only"
    end

    test "a ceiling rule takes group_by: a key column index", %{tmp_dir: dir} do
      for column <- [0, 2] do
        assert {:ok, %Config{rules: [r]}} =
                 Config.from_keyword([rules: [r: [source: TestSource, group_by: column]]], dir)

        assert r.opts[:group_by] == column
      end

      {:ok, %Config{rules: [ungrouped]}} =
        Config.from_keyword([rules: [r: [source: TestSource]]], dir)

      {:ok, %Config{rules: [grouped]}} =
        Config.from_keyword([rules: [r: [source: TestSource, group_by: 1]]], dir)

      refute ungrouped.digest == grouped.digest
    end

    test "a group_by: that is not a non-negative integer is an error naming the rule", %{
      tmp_dir: dir
    } do
      for value <- [-1, 1.0, "2", :callee, nil] do
        assert {:error, msg} =
                 Config.from_keyword([rules: [r: [source: TestSource, group_by: value]]], dir)

        assert msg ==
                 "rule :r: group_by must be a non-negative integer (a key column index), " <>
                   "got: #{inspect(value)}"
      end
    end

    test "group_by: on another policy's rule is an error saying so", %{tmp_dir: dir} do
      assert {:error, msg} =
               Config.from_keyword([rules: [r: [source: TestLedgerSource, group_by: 1]]], dir)

      assert msg ==
               "rule :r: group_by applies to ceiling rules only; this rule's policy is :ledger"
    end
  end

  describe "allow_rise:" do
    defp hard(extra), do: [source: TestSource] ++ extra

    test "a hard ceiling rule takes to: and reason:", %{tmp_dir: dir} do
      allow = [to: 24, reason: "tenant migration, paid back in January"]

      assert {:ok, %Config{rules: [r]}} =
               Config.from_keyword([rules: [r: hard(allow_rise: allow)]], dir)

      assert r.opts[:allow_rise] == allow
      assert r.tier == :hard

      # It is part of the rule's definition.
      {:ok, %Config{rules: [plain]}} = Config.from_keyword([rules: [r: hard([])]], dir)
      refute plain.digest == r.digest

      # The debt tags source takes it too.
      assert {:ok, %Config{rules: [_]}} =
               Config.from_keyword(
                 [rules: [d: [source: :debt_tags, allow_rise: allow]]],
                 dir
               )
    end

    test "both keys are required, and to: is a positive integer, reason: a non-blank string", %{
      tmp_dir: dir
    } do
      for {bad, message} <- [
            {[to: 24], "rule :r: allow_rise needs reason: and to:, missing reason:"},
            {[reason: "x"], "rule :r: allow_rise needs reason: and to:, missing to:"},
            {[], "rule :r: allow_rise needs reason: and to:, missing to:"},
            {[to: 0, reason: "x"], "rule :r: allow_rise to: must be a positive integer, got: 0"},
            {[to: 2.5, reason: "x"],
             "rule :r: allow_rise to: must be a positive integer, got: 2.5"},
            {[to: "24", reason: "x"],
             ~s(rule :r: allow_rise to: must be a positive integer, got: "24")},
            {[to: 24, reason: ""],
             ~s(rule :r: allow_rise reason: must be a non-blank string, got: "")},
            {[to: 24, reason: " \n"],
             ~s(rule :r: allow_rise reason: must be a non-blank string, got: " \\n")},
            {[to: 24, reason: :migration],
             "rule :r: allow_rise reason: must be a non-blank string, got: :migration"}
          ] do
        assert Config.from_keyword([rules: [r: hard(allow_rise: bad)]], dir) == {:error, message}
      end
    end

    test "other keys, duplicates and things that are no keyword list are errors", %{tmp_dir: dir} do
      assert {:error, msg} =
               Config.from_keyword(
                 [rules: [r: hard(allow_rise: [to: 24, reason: "x", until: 1])]],
                 dir
               )

      assert msg ==
               "unknown key :until in rule :r allow_rise; known keys: :to, :reason"

      assert {:error, "duplicate key :to in rule :r allow_rise"} =
               Config.from_keyword(
                 [rules: [r: hard(allow_rise: [to: 24, to: 25, reason: "x"])]],
                 dir
               )

      for bad <- [24, "24", nil, [1, 2], %{to: 24}] do
        assert {:error, msg} = Config.from_keyword([rules: [r: hard(allow_rise: bad)]], dir)

        assert msg ==
                 "rule :r: allow_rise must be a keyword list with to: and reason:, got: #{inspect(bad)}"
      end
    end

    test "a rule whose rise is never refused has nothing to allow", %{tmp_dir: dir} do
      allow = [to: 24, reason: "x"]

      for tier <- [:reviewed, :advisory] do
        assert {:error, msg} =
                 Config.from_keyword([rules: [r: hard(tier: tier, allow_rise: allow)]], dir)

        assert msg =~ "rule :r: allow_rise is for hard rules only"
        assert msg =~ "never refused"
        assert msg =~ inspect(tier)
      end
    end

    test "a rule with no ceiling has no rise to allow", %{tmp_dir: dir} do
      allow = [to: 24, reason: "x"]

      for {policy, name} <- [{nil, "ledger"}, {:signal, "signal"}] do
        spec =
          [source: TestLedgerSource, allow_rise: allow] ++
            if(policy, do: [policy: policy], else: [])

        assert {:error, msg} = Config.from_keyword([rules: [r: spec]], dir)

        assert msg =~ "rule :r: allow_rise applies to ceiling rules only"
        assert msg =~ "a #{name} rule has no ceiling"
      end
    end
  end

  describe "skip_unavailable_sources: true" do
    test "leaves out the rules whose source module is not there, and only those" do
      config = [
        rules: [
          own: [source: NotCompiled.Yet, policy: :ledger, anything: 1],
          todo: [source: :regex, regex: ~r/TODO/]
        ]
      ]

      assert {:error, message} = Config.from_keyword(config, "/project")
      assert message == "rule :own: source module NotCompiled.Yet is not available"

      assert {:ok, %Config{rules: [%{name: :todo}]}} =
               Config.from_keyword(config, "/project", skip_unavailable_sources: true)
    end

    test "a mistyped built-in source names the built-in ones" do
      assert {:error, message} =
               Config.from_keyword([rules: [own: [source: :regexp, regex: ~r/x/]]], "/project")

      assert message ==
               "rule :own: unknown source :regexp; built in: :pattern, :regex, :debt_tags; " <>
                 "or a module that implements DebtCeiling.Source"
    end

    test "pattern and regex rules do not take the signal policy" do
      for rule <- [[pattern: "TODO", policy: :signal], [regex: ~r/TODO/, policy: :signal]] do
        assert {:error, message} = Config.from_keyword([rules: [own: rule]], "/project")
        assert message =~ "supports only policy :ceiling or :ledger, got: :signal"
      end
    end

    test "a regex: key implies the regex source" do
      assert {:ok, %Config{rules: [%{source: DebtCeiling.Sources.Regex}]}} =
               Config.from_keyword([rules: [own: [regex: ~r/TODO/]]], "/project")

      assert {:error, "rule :own has no source (set source:, pattern: or regex:)"} =
               Config.from_keyword([rules: [own: [policy: :ceiling]]], "/project")
    end

    test "any other problem with a rule is still an error" do
      for {rule, message} <- [
            {[policy: :ceiling], "rule :own has no source"},
            {[source: "x"], "rule :own has an invalid source"},
            {:nonsense, "rule :own must be a keyword list"}
          ] do
        assert {:error, error} =
                 Config.from_keyword([rules: [own: rule]], "/project",
                   skip_unavailable_sources: true
                 )

        assert error =~ message
      end
    end
  end

  describe "debt_tags" do
    test "are validated and built into tags at load", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, ".debt_ceiling.exs"),
        ~s([debt_tags: [{HTTPoison, reason: "use Req", instead: "Req"}, ) <>
          ~s({{Jason, :decode!, 1}, reason: "use MyApp.JSON.decode!/1"}]])
      )

      assert {:ok, %Config{debt_tags: [poison, jason]}} = Config.load(dir)

      assert %DebtCeiling.Tags.Tag{target: HTTPoison, instead: "Req", source: :config} = poison
      assert %DebtCeiling.Tags.Tag{target: {Jason, :decode!, 1}, on_due: nil} = jason
    end

    test "default to none", %{tmp_dir: dir} do
      assert {:ok, %Config{debt_tags: []}} = Config.from_keyword([], dir)
    end

    test "a bad entry is a config error naming it", %{tmp_dir: dir} do
      assert Config.from_keyword([debt_tags: [{HTTPoison, untill: ~D[2027-01-01]}]], dir) ==
               {:error,
                "debt_tags[0] (HTTPoison): unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline; reason is required"}

      assert Config.from_keyword([debt_tags: :none], dir) ==
               {:error,
                "debt_tags must be a list of {Module, opts} or {{Module, :fun, arity}, opts}"}
    end
  end

  describe "deadlines" do
    test "on_due defaults to :warn", %{tmp_dir: dir} do
      assert {:ok, %Config{deadlines: [on_due: :warn]}} = Config.from_keyword([], dir)

      assert {:ok, %Config{deadlines: [on_due: :warn]}} =
               Config.from_keyword([deadlines: []], dir)
    end

    test "on_due may be :fail", %{tmp_dir: dir} do
      assert {:ok, %Config{deadlines: [on_due: :fail]}} =
               Config.from_keyword([deadlines: [on_due: :fail]], dir)
    end

    test "a bad value, an unknown key or a non-keyword is a config error", %{tmp_dir: dir} do
      for {deadlines, message} <- [
            {[on_due: :error], "deadlines: on_due must be :warn or :fail, got: :error"},
            {[on_due: nil], "deadlines: on_due must be :warn or :fail, got: nil"},
            {[ondue: :fail], "unknown key :ondue in deadlines; known keys: :on_due"},
            {[on_due: :warn, on_due: :fail], "duplicate key :on_due in deadlines"},
            {:fail, "deadlines must be a keyword list, got: :fail"},
            {[:fail], "deadlines must be a keyword list, got: [:fail]"}
          ] do
        assert Config.from_keyword([deadlines: deadlines], dir) == {:error, message}
      end
    end
  end

  describe "a value that is not what it should be is an error, never a crash" do
    test "a nil exclude is none", %{tmp_dir: dir} do
      assert {:ok, %Config{exclude: []}} = Config.from_keyword([exclude: nil], dir)

      assert {:ok, %Config{rules: [%{exclude: []}]}} =
               Config.from_keyword([rules: [a: [pattern: {:module, Foo}, exclude: nil]]], dir)
    end

    test "text that is not UTF-8 is not a path or a glob", %{tmp_dir: dir} do
      bad = <<255, 254>>
      rule = [pattern: {:module, Foo}]

      for keyword <- [
            [exclude: [bad]],
            [paths: [bad]],
            [rules: [a: rule ++ [exclude: [bad]]]],
            [rules: [a: rule ++ [paths: [bad]]]],
            [rules: [a: rule ++ [allowed_in: [bad]]]]
          ] do
        assert {:error, message} = Config.from_keyword(keyword, dir)
        assert is_binary(message) and String.valid?(message)
      end
    end

    test "whatever a key is given", %{tmp_dir: dir} do
      values = [nil, 1, :a, "x", %{}, {1}, [nil], [1], [:a], ["a\0b"], [<<255>>], [[]], [%{}]]

      for key <- [:exclude, :paths, :packs, :strict, :deadlines, :debt_tags, :rules],
          value <- values do
        assert match?(
                 {tag, _} when tag in [:ok, :error],
                 Config.from_keyword([{key, value}], dir)
               )
      end

      for key <- [:paths, :exclude, :allowed_in, :regex, :pattern, :policy, :group_by],
          value <- values,
          source <- [
            [pattern: {:module, Foo}],
            [source: :regex, regex: "x"],
            [source: :debt_tags]
          ] do
        keyword = [rules: [r: [{key, value} | source]]]
        assert match?({tag, _} when tag in [:ok, :error], Config.from_keyword(keyword, dir))
      end
    end
  end

  describe "strict" do
    test "is false unless the config says so", %{tmp_dir: dir} do
      assert {:ok, %Config{strict: false}} = Config.from_keyword([], dir)
      assert {:ok, %Config{strict: false}} = Config.from_keyword([strict: false], dir)
      assert {:ok, %Config{strict: true}} = Config.from_keyword([strict: true], dir)
    end

    test "must be a boolean", %{tmp_dir: dir} do
      assert Config.from_keyword([strict: :compiler], dir) ==
               {:error, "strict must be true or false, got: :compiler"}
    end
  end
end
