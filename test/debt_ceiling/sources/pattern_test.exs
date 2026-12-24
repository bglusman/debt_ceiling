defmodule DebtCeiling.Sources.PatternTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}
  alias DebtCeiling.Sources.Pattern

  @root Path.expand("../../fixtures/pattern", __DIR__)
  @get_env {:call, Application, :get_env}

  defp run(files, opts, root \\ @root) do
    rule = Rule.new(name: :reads, source: Pattern, policy: :ceiling, tier: :hard, opts: opts)

    ctx = %Context{
      root: root,
      config: %Config{root: root},
      rule: rule,
      cache_dir: Path.join(root, "_build/debt_ceiling"),
      today: ~D[2026-12-21],
      files: files
    }

    Pattern.findings(ctx, opts)
  end

  # {line, scope} of each finding in `file`.
  defp found(file, pattern, opts \\ []) do
    assert {:ok, findings} = run([file], [pattern: pattern] ++ opts)
    Enum.map(findings, &{&1.line, &1.scope})
  end

  defp lines(file, pattern, opts \\ []),
    do: file |> found(pattern, opts) |> Enum.map(&elem(&1, 0))

  describe "the source contract" do
    test "id, default policy and option keys" do
      assert Pattern.id() == :pattern
      assert Pattern.default_policy() == :ceiling
      assert Pattern.option_keys() == [:pattern, :except, :allowed_in, :exempt_marker]
    end

    test "explain/1 says what the rule counts, where it is allowed and what exempts it" do
      opts = [
        pattern: {:call, Application, [:get_env, :fetch_env]},
        allowed_in: ["lib/my_app/config.ex", "test/**"],
        exempt_marker: "# seam:"
      ]

      assert Pattern.explain(opts) ==
               """
               Counts each call to Application.get_env, Application.fetch_env in .ex and .exs \
               files, read as Elixir AST (aliases and imports resolved; nothing is compiled).
               Not counted in: lib/my_app/config.ex, test/**
               Exempt: a line with a comment after code that contains "# seam:", and a line with such a comment alone on it and the line after.\
               """
    end

    test "explain/1 without allowed_in or exempt_marker says so" do
      assert Pattern.explain(pattern: {:struct, URI}) ==
               """
               Counts each use of %URI{} in .ex and .exs files, read as Elixir AST (aliases and \
               imports resolved; nothing is compiled).
               Not counted in: (no files)
               Exempt: nothing (no exempt_marker)\
               """
    end
  end

  describe "calls" do
    test "counts a call made directly, through an alias, an import, a pipe and captures" do
      mod = Fixture.ConfigReads

      assert found("lib/config_reads.ex", @get_env) == [
               {5, {mod, :body}},
               {8, {mod, :direct, 1}},
               {9, {mod, :aliased, 1}},
               {10, {mod, :imported, 1}},
               {11, {mod, :three, 1}},
               {12, {mod, :piped, 1}},
               {13, {mod, :captured, 0}},
               {16, {mod, :captured_import, 0}}
             ]
    end

    test "the arity form counts only that arity, piped and captured calls included" do
      assert lines("lib/config_reads.ex", {:call, Application, :get_env, 2}) ==
               [5, 8, 9, 10, 12, 13, 16]
    end

    test "a list of names, and :any, which ignores typespecs and imports without only:" do
      both = {:call, Application, [:get_env, :fetch_env]}
      assert lines("lib/config_reads.ex", both) == [5, 8, 9, 10, 11, 12, 13, 14, 16]
      any = {:call, Application, :any}
      assert lines("lib/config_reads.ex", any) == [5, 8, 9, 11, 12, 13, 14]
      assert lines("lib/imports.ex", any) == [5]
    end

    test "a default argument counts in the function's arity" do
      assert {14, {Fixture.ConfigReads, :fetch, 2}} in found(
               "lib/config_reads.ex",
               {:call, Application, :fetch_env}
             )
    end

    test "imports honour only:, except: and lexical scope" do
      assert lines("lib/imports.ex", @get_env) == [12, 18]
      assert lines("lib/imports.ex", {:call, Application, [:get_env, :fetch_env]}) == [5, 12, 18]
    end

    test "a definition's head is not a call, but its defaults and guards are walked" do
      mod = Fixture.Definitions
      file = "lib/definitions.ex"

      assert lines(file, {:call, Kernel, :send}) == []
      assert lines(file, {:call, Kernel, :spawn}) == []
      assert lines(file, {:call, Kernel, :is_small}) == []
      assert found(file, {:call, Kernel, :is_pid}) == [{2, {mod, :send, 2}}]
      assert found(file, {:call, Kernel, :is_integer}) == [{4, {mod, :is_small, 1}}]
      assert found(file, @get_env) == [{5, {mod, :defaults, 1}}]
      assert found(file, {:call, Kernel, :inspect}) == [{6, {mod, :kernel_default, 1}}]
    end

    test "an Erlang module call" do
      assert found("lib/nested.ex", {:call, :ets, :new}) == [{17, {Fixture.Outer, :ets, 0}}]
    end
  end

  describe "evasions" do
    setup {DebtCeiling.Test.TmpDir, :unique}

    defp lines_in(dir, source, pattern) do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/evasion.ex"), source)
      assert {:ok, findings} = run(["lib/evasion.ex"], [pattern: pattern], dir)
      Enum.map(findings, & &1.line)
    end

    test "an apply/3 whose module or function is a module attribute or an unquote is not seen",
         %{tmp_dir: dir} do
      # Debt tags read the expanded code and count lines 3 and 4; a pattern rule reads the source.
      source = """
      defmodule P11.Cart do
        @m Application
        def a, do: apply(@m, :get_env, [:app, :k])
        defmacro b(name), do: quote(do: apply(Application, unquote(name), [:app, :k]))
        def c, do: apply(Application, :get_env, [:app, :k])
      end
      """

      assert lines_in(dir, source, @get_env) == [5]
    end

    test "a parenless pipe into an imported function is a call", %{tmp_dir: dir} do
      source = """
      defmodule P04 do
        import Process, only: [sleep: 1]
        def a, do: 0 |> sleep
        def b, do: 0 |> Process.sleep
      end
      """

      assert lines_in(dir, source, {:call, Process, :sleep}) == [3, 4]
      assert lines_in(dir, source, {:call, Process, :sleep, 1}) == [3, 4]
    end

    test "a match pattern matches piped calls, and a piped pattern matches calls", %{
      tmp_dir: dir
    } do
      source = """
      defmodule P04 do
        def a, do: :k |> Process.put(:v)
        def b, do: Process.put(:k, :v)
        def c, do: :k |> Process.put(:v) |> elem(0)
      end
      """

      assert lines_in(dir, source, {:match, quote(do: Process.put(_, _))}) == [2, 3, 4]
      assert lines_in(dir, source, {:match, quote(do: _ |> Process.put(_))}) == [2, 3, 4]
    end

    test "a match pattern's Erlang module matches an alias of it", %{tmp_dir: dir} do
      source = """
      defmodule P04 do
        alias :ets, as: E
        def a, do: E.new(:t, [:set])
        def b, do: :ets.new(:t, [:set])
        def c(mod), do: mod.new(:t, [:set])
      end
      """

      assert lines_in(dir, source, {:match, quote(do: :ets.new(_, _))}) == [3, 4]
      assert lines_in(dir, source, {:match, quote(do: E.new(_, _))}) == []
    end

    test "a bare module atom counts as a module reference, but not a module's name", %{
      tmp_dir: dir
    } do
      source = """
      defmodule P04.Legacy do
        def go, do: :ok
      end

      defmodule :"Elixir.P04.Named" do
        alias :"Elixir.P04.Legacy", as: L
        def a, do: apply(:"Elixir.P04.Legacy", :go, [])
        def b, do: [mod: P04.Legacy, other: :"Elixir.P04.Legacy"]
        def c, do: P04.Legacy.go()
        def d, do: &:ets.new/2
        def e, do: apply(:ets, :new, [:t, []])
        def f(mod), do: apply(mod, :go, [])
      end
      """

      assert lines_in(dir, source, {:module, P04.Legacy}) == [7, 8, 8, 9]
      assert lines_in(dir, source, {:module, P04.Named}) == []

      # An Erlang module's name is an ordinary atom, so `apply(:ets, ...)` (line 11) is not counted.
      assert lines_in(dir, source, {:module, :ets}) == [10]
    end

    test "an Erlang module counts only in remote calls and captures", %{tmp_dir: dir} do
      source = """
      defmodule P04 do
        def a, do: :ets.new(:t, [])
        def b, do: &:ets.insert/2
        def c, do: [store: :ets]
        def d(:ets), do: :ok
        def e(x) do
          case x do
            :ets -> :ets.info(:t)
          end
        end
        def f, do: apply(:ets, :new, [:t, []])
        import :ets, only: [new: 2]
      end
      """

      assert lines_in(dir, source, {:module, :ets}) == [2, 3, 8]
    end
  end

  describe "modules and nesting" do
    test "nested modules join names, resolve __MODULE__ and keep their aliases inside" do
      inner = Fixture.Outer.Inner
      assert found("lib/nested.ex", @get_env) == [{7, {inner, :read, 0}}]
      assert found("lib/nested.ex", {:struct, inner}) == [{8, {inner, :self_struct, 0}}]
    end

    test "the nested module's automatic alias and alias __MODULE__.X, as:" do
      inner = Fixture.Outer.Inner
      assert lines("lib/nested.ex", {:call, inner, :x}) == [14]

      assert found("lib/nested.ex", {:call, inner, :y}) == [
               {15, {Fixture.Outer, :module_alias, 0}}
             ]
    end

    test "a module reference through a multi-alias, not counting the alias line" do
      assert lines("lib/nested.ex", {:module, Fixture.Other}) == [16]
    end

    test "a module reference counts imports, specs and aliased uses" do
      assert lines("lib/config_reads.ex", {:module, Application}) ==
               [3, 5, 7, 8, 9, 11, 12, 13, 14]
    end

    test "an Erlang module reference" do
      assert lines("lib/nested.ex", {:module, :ets}) == [17]
    end

    test "code outside a module has no scope" do
      assert found("scripts/run.exs", @get_env) == [{1, nil}]
    end

    test "findings in defprotocol and defimpl bodies carry their module" do
      %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})
      File.mkdir_p!(Path.join(dir, "lib"))

      File.write!(Path.join(dir, "lib/p.ex"), """
      defmodule P04.Legacy do
        defimpl String.Chars, for: P04.Legacy do
          def to_string(_), do: Application.get_env(:p04, :in_defimpl)
        end
      end

      defprotocol P04.Proto do
        @fallback Application.get_env(:p04, :in_protocol)
        def f(x)
      end
      """)

      assert {:ok, findings} = run(["lib/p.ex"], [pattern: @get_env], dir)

      assert Enum.map(findings, &{&1.line, &1.scope}) == [
               {3, {String.Chars.P04.Legacy, :to_string, 1}},
               {8, {P04.Proto, :body}}
             ]
    end
  end

  describe "structs, attributes and match" do
    test "a struct counts construction, match and update, not M.new() or typespecs" do
      assert lines("lib/structs.ex", {:struct, Fixture.User}) == [4, 5, 7]
    end

    test "an attribute counts its uses" do
      assert found("lib/attributes.ex", {:attribute, :doc}) == [
               {4, {Fixture.Attributes, :body}},
               {7, {Fixture.Attributes, :body}}
             ]
    end

    test "match counts structural matches with aliases expanded" do
      pattern = {:match, quote(do: Process.put(_, _))}
      assert lines("lib/process.ex", pattern) == [4, 5]
    end

    test "a variable in a match pattern matches any subtree" do
      pattern = {:match, quote(do: Process.put(key, 1))}
      assert lines("lib/process.ex", pattern) == [4]
    end
  end

  describe "allowed_in and exempt_marker" do
    test "an allowed file is not counted, by exact path or glob" do
      assert lines("lib/config_reads.ex", @get_env, allowed_in: ["lib/config_reads.ex"]) == []
      assert lines("lib/config_reads.ex", @get_env, allowed_in: ["./lib/config_*.ex"]) == []
      assert lines("lib/config_reads.ex", @get_env, allowed_in: ["lib/other.ex"]) != []
    end

    test "a marker on the line above exempts; further away or another comment does not" do
      assert lines("lib/exempt.ex", @get_env) == [3, 6, 8]
      assert lines("lib/exempt.ex", @get_env, exempt_marker: "# seam:") == [6, 8]
    end

    test "a trailing marker exempts only its own line; a standalone one the next" do
      %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})

      File.write!(Path.join(dir, "a.ex"), """
      Application.get_env(:app, :a) # seam: allowed
      Application.get_env(:app, :b)
      # seam: standalone
      Application.get_env(:app, :c)
      Application.get_env(:app, :d) # other
      """)

      opts = [pattern: @get_env, exempt_marker: "# seam:"]
      assert {:ok, findings} = run(["a.ex"], opts, dir)
      assert Enum.map(findings, & &1.line) == [2, 5]
    end
  end

  describe "findings" do
    test "carry the rule, kind, file and message" do
      assert {:ok, [a | _]} = run(["lib/config_reads.ex"], pattern: @get_env)
      assert a.rule == :reads and a.kind == :pattern and a.file == "lib/config_reads.ex"
      assert a.message =~ "Application.get_env"
      assert a.key == ["lib/config_reads.ex"]
    end

    test "use the rule's message when given" do
      assert {:ok, [f | _]} = run(["lib/exempt.ex"], pattern: @get_env, message: "Use Cfg.")
      assert f.message == "Use Cfg."
    end

    test "default messages name each pattern form" do
      for {pattern, text} <- [
            {{:call, Application, [:get_env, :fetch_env]}, "Application.get_env"},
            {{:call, Application, :any, 2}, "Application"},
            {{:module, Fixture.Other}, "Fixture.Other"},
            {{:struct, Fixture.User}, "%Fixture.User{}"},
            {{:attribute, :doc}, "@doc"},
            {{:match, quote(do: Process.put(_, _))}, "Process.put(_, _)"}
          ] do
        files =
          ~w(lib/config_reads.ex lib/nested.ex lib/structs.ex lib/attributes.ex lib/process.ex)

        assert {:ok, [f | _]} = run(files, pattern: pattern)
        assert f.message =~ text
      end
    end

    test "files across the list are all searched and non-Elixir files are skipped" do
      assert {:ok, findings} =
               run(["README.md", "lib/exempt.ex", "scripts/run.exs"], pattern: @get_env)

      assert Enum.map(findings, & &1.file) |> Enum.uniq() == ["lib/exempt.ex", "scripts/run.exs"]
    end
  end

  describe "bad source files" do
    setup {DebtCeiling.Test.TmpDir, :unique}

    test "an unclosed parenthesis reports the line of the token that breaks it", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))

      File.write!(
        Path.join(dir, "lib/bad.ex"),
        "defmodule Bad do\n  def f do\n    x = (1 +\n  end\nend\n"
      )

      assert run(["lib/bad.ex"], [pattern: @get_env], dir) ==
               {:error, "lib/bad.ex:4: unexpected reserved word: end"}
    end

    test "a missing terminator reports the line where the file ends", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "open.ex"), "defmodule Open do
")

      assert run(["open.ex"], [pattern: @get_env], dir) ==
               {:error, "open.ex:2: missing terminator: end"}
    end

    test "a mismatched delimiter reports the line of the bad token", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bad.ex"), "defmodule Bad do\n  def f(\n  x))\nend\n")
      assert {:error, "bad.ex:3: " <> _} = run(["bad.ex"], [pattern: @get_env], dir)
    end

    test "invalid UTF-8 is an error naming the file", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bin.ex"), <<"x = \"", 255, "\"">>)
      assert {:error, msg} = run(["bin.ex"], [pattern: @get_env], dir)
      assert msg =~ "bin.ex" and msg =~ "UTF-8"
    end

    test "an unreadable file is an error naming it", %{tmp_dir: dir} do
      assert {:error, msg} = run(["missing.ex"], [pattern: @get_env], dir)
      assert msg =~ "missing.ex"
    end

    test "an allowed file is not read", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "bad.ex"), "defmodule (")
      assert {:ok, []} = run(["bad.ex"], [pattern: @get_env, allowed_in: ["bad.ex"]], dir)
    end
  end

  describe "validate_opts/1" do
    test "accepts every pattern form and returns the options" do
      for pattern <- [
            {:call, Application, :get_env},
            {:call, Application, [:get_env, :fetch_env]},
            {:call, :ets, :any},
            {:call, Application, :get_env, 2},
            {:module, Application},
            {:struct, URI},
            {:attribute, :doc},
            {:match, quote(do: Process.put(_, _))}
          ] do
        opts = [pattern: pattern, allowed_in: ["lib/a.ex", "lib/**/*.ex"], exempt_marker: "# s"]
        assert Pattern.validate_opts(opts) == {:ok, opts}
      end
    end

    test "rejects a missing or malformed pattern, naming the value" do
      assert {:error, msg} = Pattern.validate_opts([])
      assert msg =~ "pattern"

      for bad <- [
            "Application.get_env",
            {:call, "Application", :get_env},
            {:call, nil, :get_env},
            {:call, Application, "get_env"},
            {:call, Application, []},
            {:call, Application, [:get_env, "x"]},
            {:call, Application, :get_env, -1},
            {:call, Application, :get_env, :two},
            {:module, "M"},
            {:struct, true},
            {:attribute, "doc"},
            {:match, {:bad, :meta, []}},
            {:match, 1},
            {:match, quote(do: {_, _})},
            {:match, quote(do: x)},
            {:bogus, Application}
          ] do
        assert {:error, msg} = Pattern.validate_opts(pattern: bad)
        assert msg =~ inspect(bad), "#{inspect(bad)}: #{msg}"
      end
    end

    test "rejects bad allowed_in, exempt_marker and message values" do
      for {key, bad, text} <- [
            {:allowed_in, "lib/a.ex", "allowed_in"},
            {:allowed_in, [:lib], "allowed_in"},
            {:allowed_in, ["lib/[a"], "lib/[a"},
            {:exempt_marker, :seam, "exempt_marker"},
            {:exempt_marker, "", "exempt_marker"},
            {:message, :m, "message"}
          ] do
        assert {:error, msg} = Pattern.validate_opts([{:pattern, @get_env}, {key, bad}])
        assert msg =~ text
      end
    end

    test "findings/2 returns the validation error for unvalidated options" do
      assert {:error, msg} = run(["lib/exempt.ex"], pattern: {:bogus, 1})
      assert msg =~ "{:bogus, 1}"
    end
  end
end
