defmodule Mix.Tasks.Compile.DebtCeilingTest do
  # Each test compiles a throwaway project with a `mix` of its own, so it shares no state.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Baseline

  setup {DebtCeiling.Test.TmpDir, :unique}

  @pricing """
  defmodule Shop.Pricing do
    @doc debt: [reason: "pricing v1", instead: "Shop.Pricing.quote/2", until: ~D[2027-06-30]]
    def compute(a, b), do: a * b
    def quote(a, b), do: a * b
  end
  """

  @orders """
  defmodule Shop.Orders do
    def total(x), do: Shop.Pricing.compute(x, 2)
  end
  """

  @tag_row ["lib/pricing.ex", "(tag)", "Shop.Pricing.compute/2"]
  @total_row ["lib/orders.ex", "Shop.Orders.total/1", "Shop.Pricing.compute/2"]

  # The debt rule's source, defined by the config itself when the package has none of that name.
  @hard_rule """
  unless Code.ensure_loaded?(DebtCeiling.Sources.DebtTags) do
    defmodule DebtCeiling.Sources.DebtTags do
      def findings(_ctx, _opts), do: {:ok, []}
    end
  end

  [rules: [owed: [source: DebtCeiling.Sources.DebtTags, policy: :ceiling]]]
  """

  defp shop(dir, files \\ %{}) do
    defaults = %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => "[]",
      "lib/pricing.ex" => @pricing,
      "lib/orders.ex" => @orders
    }

    write(dir, Map.merge(defaults, files))
  end

  defp baseline(dir, rows, rule \\ :debt_calls),
    do: :ok = Baseline.write(dir, %Baseline{rule: rule, rows: Map.new(rows)})

  defp compile(dir, args \\ [], mix_env \\ nil) do
    {output, status} = mix(dir, ["compile" | args], mix_env)
    {status, debt_lines(output), output}
  end

  defp strict(source), do: String.replace(source, "debt: [", "debt: [strict: true, ")

  defp with_new_call do
    """
    defmodule Shop.Orders do
      def total(x), do: Shop.Pricing.compute(x, 2)
      def tax(x), do: Shop.Pricing.compute(x, 3)
    end
    """
  end

  describe "without a config" do
    test "does nothing", %{tmp_dir: dir} do
      dir |> shop() |> Path.join(".debt_ceiling.exs") |> File.rm!()

      assert {0, [], _} = compile(dir)
      refute File.exists?(Path.join(dir, "_build/dev/debt_ceiling/apps"))
    end
  end

  describe "new and known calls" do
    test "a call its baseline has is summed up once; a new one warns until it is gone", %{
      tmp_dir: dir
    } do
      shop(dir, %{".debt_ceiling.exs" => @hard_rule})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}], :owed)

      assert {0, lines, _} = compile(dir)
      assert lines == ["debt: 1 known call site of tagged code in files just compiled"]

      # Nothing was compiled, so there is nothing to sum up.
      assert {0, [], _} = compile(dir)

      write(dir, %{"lib/orders.ex" => with_new_call()})

      warning = """
      debt: Shop.Orders.tax/1 now calls Shop.Pricing.compute/2 (pricing v1, due 2027-06-30).
        Use Shop.Pricing.quote/2. This raises its ceiling 2 -> 3; CI refuses the rise.\
      """

      assert {0, [^warning, "debt: 1 known call site" <> _], _} = compile(dir)
      assert {0, [^warning], _} = compile(dir)

      write(dir, %{"lib/orders.ex" => @orders})
      assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
    end

    test "a renamed caller keeps the ceiling", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => strict(@pricing)})
      renamed = ["lib/orders.ex", "Shop.Orders.before/1", "Shop.Pricing.compute/2"]
      baseline(dir, [{@tag_row, 1}, {renamed, 1}])

      # Not even a strict tag fails the compile for it.
      assert {0, [line], _} = compile(dir, ["--warnings-as-errors"])
      assert line =~ "debt: Shop.Orders.total/1 now calls Shop.Pricing.compute/2 ("

      assert line =~
               "Its ceiling of 2 holds; run mix debt_ceiling to update .debt_ceiling/debt_calls"
    end

    test "a tag without a ceiling gets one message for all its calls and never fails", %{
      tmp_dir: dir
    } do
      shop(dir, %{"lib/pricing.ex" => strict(@pricing), "lib/orders.ex" => with_new_call()})

      assert {0, [line], _} = compile(dir, ["--warnings-as-errors"])
      assert line =~ "debt: Shop.Pricing.compute/2 is tagged as debt (pricing v1, due 2027-06-30)"

      assert line =~
               "has no ceiling yet: 2 call sites in shop.\n  Add a rule with source: :debt_tags"
    end

    test "only the rule's paths count, and test support does not", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, elixirc_paths: ["lib", "support"])),
        ".debt_ceiling.exs" => ~s([exclude: ["lib/legacy/"]]),
        "support/case.ex" => String.replace(@orders, "Shop.Orders", "Shop.Case"),
        "lib/legacy/old.ex" => String.replace(@orders, "Shop.Orders", "Shop.Legacy")
      })

      baseline(dir, [{@tag_row, 1}])

      assert {0, [line], _} = compile(dir)
      assert line =~ "debt: Shop.Orders.total/1 now calls"
      assert line =~ "This raises its ceiling 1 -> 2."
    end

    test "a config tag covers a dependency and wins over a doc tag", %{tmp_dir: dir} do
      write(dir, %{
        "dep/mix.exs" => """
        defmodule Old.MixProject do
          use Mix.Project
          def project, do: [app: :old, version: "0.1.0"]
        end
        """,
        "dep/lib/old.ex" => """
        defmodule Old do
          @doc debt: [reason: "from the dependency's docs"]
          def go, do: :ok
          def stop, do: :ok
        end
        """
      })

      app = Path.join(dir, "app")

      shop(app, %{
        "mix.exs" => mix_exs(:shop, ~s(, deps: [{:old, path: "../dep"}])),
        ".debt_ceiling.exs" => """
        [debt_tags: [
          {{Shop.Pricing, :compute, 2}, reason: "from the config"},
          {{Old, :stop, 0}, reason: "use New"}
        ]]
        """,
        "lib/orders.ex" => """
        defmodule Shop.Orders do
          def total(x), do: Shop.Pricing.compute(x, 2)
          def go, do: {Old.go(), Old.stop()}
        end
        """
      })

      assert {0, lines, _} = compile(app)

      assert [
               "debt: Old.go/0 is tagged as debt (from the dependency's docs)" <> _,
               "debt: Old.stop/0 is tagged as debt (use New)" <> _,
               "debt: Shop.Pricing.compute/2 is tagged as debt (from the config)" <> _
             ] = lines
    end
  end

  describe "a function with default arguments" do
    @optional """
    defmodule Shop.Pricing do
      @doc debt: [reason: "v1"]
      def compute(a, b \\\\ 1), do: a * b
      def quote(a, b \\\\ 1), do: a * b
    end
    """

    @both """
    defmodule Shop.Orders do
      def one(x), do: Shop.Pricing.compute(x)
      def two(x), do: Shop.Pricing.compute(x, 2)
    end
    """

    test "has one ceiling, whatever arity its calls use", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => @optional, "lib/orders.ex" => @both})

      assert {0, ["debt: Shop.Pricing.compute/2 is tagged" <> rest], _} = compile(dir)
      assert rest =~ "2 call sites in shop."

      one = ["lib/orders.ex", "Shop.Orders.one/1", "Shop.Pricing.compute/2"]
      baseline(dir, [{@tag_row, 1}, {one, 1}])

      assert {0, [line], _} = compile(dir)
      assert line =~ "debt: Shop.Orders.two/1 now calls Shop.Pricing.compute/2 (v1)."
      assert line =~ "This raises its ceiling 2 -> 3."

      # The same call with one more argument is the same debt.
      write(dir, %{
        "lib/orders.ex" => """
        defmodule Shop.Orders do
          def one(x), do: Shop.Pricing.compute(x, 2)
        end
        """
      })

      assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
    end

    test "is tagged whole by a config tag on any arity it accepts, once", %{tmp_dir: dir} do
      config = fn tags -> %{".debt_ceiling.exs" => "[debt_tags: [#{tags}]]"} end
      both = String.replace(@both, "compute", "quote")
      shop(dir, %{"lib/pricing.ex" => @optional, "lib/orders.ex" => both})

      write(dir, config.(~s({{Shop.Pricing, :quote, 1}, reason: "old"})))
      assert {0, ["debt: Shop.Pricing.quote/2 is tagged as debt (old)" <> rest], _} = compile(dir)
      assert rest =~ "2 call sites in shop."

      write(
        dir,
        config.(
          ~s({{Shop.Pricing, :quote, 1}, reason: "old"}, {{Shop.Pricing, :quote, 2}, reason: "x"})
        )
      )

      assert {0, [error], _} = compile(dir)

      assert error ==
               "debt: debt_tags[1] (Shop.Pricing.quote/2) and debt_tags[0] (Shop.Pricing.quote/1) " <>
                 "tag the same function: Shop.Pricing.quote/2 has default arguments"
    end
  end

  describe "failing a compile" do
    test "a strict tag's new call fails it with --warnings-as-errors only", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => strict(@pricing), "lib/orders.ex" => with_new_call()})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])

      assert {0, [warning, "debt: 1 known" <> _], _} = compile(dir)

      # Nothing is left to compile, and it fails all the same.
      assert {1, [^warning, failed], _} = compile(dir, ["--warnings-as-errors"])
      assert failed =~ "debt: 1 new call of tagged code fails this compile"

      # Other switches, as `mix run` passes, are ignored.
      assert {0, [^warning], _} = compile(dir, ["--no-deps-check", "--no-start"])
    end

    test "any new call fails it with warnings: :compiler and the elixirc option", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", warnings_as_errors: true"),
        "lib/orders.ex" => with_new_call()
      })

      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])

      assert {0, ["debt: Shop.Orders.tax/1 now calls" <> _ | _], _} = compile(dir)

      write(dir, %{".debt_ceiling.exs" => "[warnings: :compiler]"})
      assert {1, _, _} = compile(dir)
      assert {0, _, _} = compile(dir, ["--no-warnings-as-errors"])

      baseline(dir, [{@tag_row, 1}, {@total_row, 1}, {tax_row(), 1}])
      assert {0, [], _} = compile(dir)
    end
  end

  describe "a project compiled without docs" do
    @no_docs "debt: docs are disabled for shop; debt tags cannot be read. Turn docs on in its " <>
               "elixirc_options for this environment, or comment out the :debt_tags rule in " <>
               ".debt_ceiling.exs"

    test "is told once per compile when a rule counts debt tags, and does not fail", %{
      tmp_dir: dir
    } do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", docs: false"),
        ".debt_ceiling.exs" => @hard_rule
      })

      assert {0, [@no_docs], _} = compile(dir)
      assert {0, [@no_docs], _} = compile(dir, ["--force", "--warnings-as-errors"])
    end

    test "is told nothing when no rule does", %{tmp_dir: dir} do
      shop(dir, %{"mix.exs" => mix_exs(:shop, "", ", docs: false")})
      assert {0, [], _} = compile(dir)
      assert {0, [], _} = compile(dir)
    end

    test "still has the config's tags", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", docs: false"),
        ".debt_ceiling.exs" => "[debt_tags: [{{Shop.Pricing, :compute, 2}, reason: \"slow\"}]]"
      })

      assert {0, ["debt: Shop.Pricing.compute/2 is tagged as debt (slow)" <> _], _} = compile(dir)
      baseline(dir, [{[".debt_ceiling.exs", "(tag)", "Shop.Pricing.compute/2"], 1}])

      assert {0, [@no_docs, "debt: Shop.Orders.total/1 now calls Shop.Pricing" <> _], _} =
               compile(dir)
    end

    # Calls are judged by a committed baseline without a rule too, so a strict one may have been missed.
    test "is told also when there is only a baseline", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", docs: false"),
        "lib/pricing.ex" => strict(@pricing)
      })

      baseline(dir, [{@tag_row, 1}])

      for config <- ["[]", "[warnings: :compiler]"] do
        write(dir, %{".debt_ceiling.exs" => config})
        assert {0, [@no_docs], _} = compile(dir, ["--warnings-as-errors"])
      end
    end

    test "is told the modules when only some have none", %{tmp_dir: dir} do
      shop(dir, %{".debt_ceiling.exs" => @hard_rule})
      assert {0, _, _} = compile(dir)
      write(dir, %{"lib/pricing.ex" => @pricing <> "\n"})

      assert {0, [line], _} = compile(dir, ["--no-docs"])
      assert line =~ "debt: docs are missing for Shop.Pricing in shop; debt tags cannot be read."
    end

    # `mix debt_ceiling` reads the tags with it: a count without them would be too low.
    test "is an error for whoever counts the tags", %{tmp_dir: dir} do
      shop(dir, %{"mix.exs" => mix_exs(:shop, "", ", docs: false")})
      app = "DebtCeiling.Compiler.App.current()"

      read =
        "{:error, [message]} = DebtCeiling.Compiler.AppTags.read(#{app}, [], [], []); " <>
          "IO.puts([to_string(message.severity), \" \", message.text])"

      assert {output, 0} = mix(dir, ["run", "--no-start", "-e", read])
      assert output =~ "error " <> @no_docs
    end
  end

  describe "counted files that this environment does not compile" do
    @support_row ["test/support/case.ex", "Shop.Case.total/1", "Shop.Pricing.compute/2"]
    @strict_args ["--warnings-as-errors"]

    defp with_support(dir, files) do
      paths =
        ~s|, elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"])|

      shop(
        dir,
        Map.merge(
          %{
            "mix.exs" => mix_exs(:shop, paths),
            ".debt_ceiling.exs" => ~s([paths: ["lib", "test"]]),
            "lib/pricing.ex" => strict(@pricing),
            "test/support/case.ex" => String.replace(@orders, "Shop.Orders", "Shop.Case")
          },
          files
        )
      )
    end

    test "count by their baseline rows, and the message says so", %{tmp_dir: dir} do
      with_support(dir, %{})
      baseline(dir, [{@tag_row, 1}, {@support_row, 1}])

      # From nothing, and again.
      for _run <- 1..2 do
        assert {1, [raised, _failed], _} = compile(dir, @strict_args)

        assert raised =~
                 "This raises its ceiling 2 -> 3. 1 of its calls is counted from the baseline, as its " <>
                   "file is not compiled in this environment."
      end

      # The test environment has the call itself.
      for _run <- 1..2 do
        assert {1, [raised, _failed | _], _} = compile(dir, @strict_args, "test")
        assert raised =~ ~r/This raises its ceiling 2 -> 3\.\z/
      end
    end

    test "do not keep a moved call undecided when they hold no debt", %{tmp_dir: dir} do
      with_support(dir, %{"test/support/case.ex" => "defmodule Shop.Case do\nend\n"})

      baseline(dir, [
        {@tag_row, 1},
        {["lib/gone.ex", "Shop.Gone.total/1", "Shop.Pricing.compute/2"], 1}
      ])

      for env <- [nil, nil, "test", "test"] do
        assert {0, [holds], _} = compile(dir, @strict_args, env)
        assert holds =~ ~r/Its ceiling of 2 holds; run mix debt_ceiling to update \S+\z/
      end
    end

    test "with a known call, a moved one holds and the message says what it rests on", %{
      tmp_dir: dir
    } do
      with_support(dir, %{})
      gone = ["lib/gone.ex", "Shop.Gone.total/1", "Shop.Pricing.compute/2"]
      baseline(dir, [{@tag_row, 1}, {@support_row, 1}, {gone, 1}])

      for _run <- 1..2 do
        assert {0, [holds], _} = compile(dir, @strict_args)
        assert holds =~ "Its ceiling of 3 holds; "
        assert holds =~ "1 of its calls is counted from the baseline"
      end
    end
  end

  describe "problems" do
    test "a tag on a private function and a tag's bad keys are reported on each compile", %{
      tmp_dir: dir
    } do
      shop(dir, %{
        "lib/pricing.ex" => """
        defmodule Shop.Pricing do
          @doc debt: [reason: "v1", untill: ~D[2027-06-30]]
          def compute(a, b \\\\ 1), do: helper(a, b)

          @doc debt: [reason: "v1"]
          defp helper(a, b), do: a * b
        end
        """,
        "lib/orders.ex" => "defmodule Shop.Orders do\nend\n"
      })

      expected = [
        "debt: the tag of Shop.Pricing.compute/2 (lib/pricing.ex:3) has problems: unknown key :untill",
        "debt: @doc debt: on the private helper/2 (lib/pricing.ex:5) has no effect: Elixir drops the " <>
          "docs of private functions. Tag a public function or the module."
      ]

      assert {0, [problem, private], output} = compile(dir)
      # Elixir 1.17 knows only the line of the @doc.
      assert String.replace(problem, "pricing.ex:2)", "pricing.ex:3)") == hd(expected)
      assert private == List.last(expected)
      refute output =~ "Shop.Pricing.compute/1"

      assert {0, [^problem, ^private], _} = compile(dir)
    end

    test "a tag on a private function is reported in files no rule counts too", %{tmp_dir: dir} do
      private = """
      defmodule Shop.NAME do
        @doc debt: [reason: "v1"]
        defp helper, do: :ok
        def run, do: helper()
      end
      """

      shop(dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, elixirc_paths: ["lib", "support"])),
        ".debt_ceiling.exs" => ~s([exclude: ["lib/legacy/"]]),
        "support/case.ex" => String.replace(private, "NAME", "Case"),
        "lib/legacy/old.ex" => String.replace(private, "NAME", "Old"),
        "lib/orders.ex" => "defmodule Shop.Orders do\nend\n"
      })

      assert {0, [old, support], _} = compile(dir)
      assert old =~ "debt: @doc debt: on the private helper/0 (lib/legacy/old.ex:2)"
      assert support =~ "debt: @doc debt: on the private helper/0 (support/case.ex:2)"
      assert {0, [^old, ^support], _} = compile(dir)
    end

    test "a config, a baseline or a tag it cannot use is reported and fails nothing", %{
      tmp_dir: dir
    } do
      shop(dir, %{".debt_ceiling.exs" => "[debt_tags: [{Kernel, reason: \"r\"}]]"})

      assert {0, ["debt: debt_tags[0] (Kernel): calls to Kernel are not recorded" <> _], _} =
               compile(dir, ["--warnings-as-errors"])

      write(dir, %{".debt_ceiling.exs" => "[ruels: []]"})
      assert {0, ["debt: unknown key :ruels in config" <> _], _} = compile(dir)

      write(dir, %{
        ".debt_ceiling.exs" => "[]",
        ".debt_ceiling/debt_calls.txt" => "<<<<<<< HEAD\n=======\n>>>>>>> b\n"
      })

      assert {0, [line], _} = compile(dir)

      assert line =~
               "debt: .debt_ceiling/debt_calls.txt has merge conflict markers; run mix debt_c"

      write(dir, %{".debt_ceiling/debt_calls.txt" => "nonsense\n"})
      assert {0, ["debt: .debt_ceiling/debt_calls.txt: line 1: " <> _], _} = compile(dir)
    end

    test "files without call records are reported, not counted as zero", %{tmp_dir: dir} do
      without = String.replace(mix_exs(:shop), "tracers: [DebtCeiling.Tracer]", "")
      shop(dir, %{"mix.exs" => without})

      assert {0, [line], _} = compile(dir)

      assert line =~
               "debt: the calls in 2 files are not counted, as they have no current call record"

      assert line =~
               ": lib/orders.ex, lib/pricing.ex. Run mix compile --force, and check that Debt"
    end
  end

  describe "for Mix and editors" do
    test "returns diagnostics, keeps them for diagnostics/0, and clean/0 removes its files", %{
      tmp_dir: dir
    } do
      shop(dir, %{"lib/orders.ex" => with_new_call()})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])

      write(dir, %{
        "check.exs" => """
        {:ok, returned} = Mix.Task.rerun("compile", ["--return-errors"])
        [diagnostic] = kept = Mix.Tasks.Compile.DebtCeiling.diagnostics()
        ^kept = for %{compiler_name: "debt_ceiling"} = d <- returned, do: d
        IO.puts("at \#{Path.relative_to_cwd(diagnostic.file)}:\#{diagnostic.position}")
        IO.puts("severity \#{diagnostic.severity}")
        {:noop, _} = Mix.Task.rerun("compile.debt_ceiling", [])

        [manifest] = Mix.Tasks.Compile.DebtCeiling.manifests()
        IO.puts("manifest \#{Path.relative_to_cwd(manifest)} \#{File.exists?(manifest)}")
        true = manifest in Mix.Tasks.Compile.manifests()
        """
      })

      assert {output, 0} = mix(dir, ["run", "--no-compile", "--no-start", "check.exs"])
      assert output =~ "at lib/orders.ex:3\n"
      assert output =~ "severity warning\n"
      assert output =~ "manifest _build/dev/debt_ceiling/apps/shop.manifest true\n"

      assert {_, 0} = mix(dir, ["clean"])
      assert Path.wildcard(Path.join(dir, "_build/dev/debt_ceiling/**/*.*")) == []
      assert {0, [_, "debt: 1 known" <> _], _} = compile(dir)
    end

    test "a deleted file's call record goes, and its calls with it", %{tmp_dir: dir} do
      shop(dir)
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])
      assert {0, [_], _} = compile(dir)
      assert length(records(dir)) == 2

      File.rm!(Path.join(dir, "lib/orders.ex"))
      write(dir, %{"lib/moved.ex" => String.replace(@orders, "Shop.Orders", "Shop.Moved")})

      assert {0, [line], _} = compile(dir)
      assert line =~ "Its ceiling of 2 holds"
      assert length(records(dir)) == 2
    end
  end

  defp records(dir), do: Path.wildcard(Path.join(dir, "_build/dev/debt_ceiling/calls/*.etf"))

  defp tax_row, do: ["lib/orders.ex", "Shop.Orders.tax/1", "Shop.Pricing.compute/2"]
end
