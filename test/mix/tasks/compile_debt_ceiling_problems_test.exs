defmodule Mix.Tasks.Compile.DebtCeilingProblemsTest do
  # What makes the compiler fail a build, the problems it reports, and what it gives Mix and editors.
  use DebtCeiling.Test.CompilerCase, async: true

  alias DebtCeiling.Calls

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

    test "a strict tag's new call through apply/3 or Function.capture/3 fails it too", %{
      tmp_dir: dir
    } do
      orders = """
      defmodule Shop.Orders do
        def total(x), do: Shop.Pricing.compute(x, 2)
        def tax(x), do: apply(Shop.Pricing, :compute, [x, 3])
        def fee(x), do: Function.capture(Shop.Pricing, :compute, 2).(x, 4)
      end
      """

      shop(dir, %{"lib/pricing.ex" => strict(@pricing), "lib/orders.ex" => orders})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])

      assert {0, [tax, fee, "debt: 1 known" <> _], _} = compile(dir)
      assert tax =~ "debt: Shop.Orders.tax/1 now calls Shop.Pricing.compute/2"
      assert fee =~ "debt: Shop.Orders.fee/1 now calls Shop.Pricing.compute/2"
      assert {1, _, _} = compile(dir, ["--warnings-as-errors"])
    end

    test "any new call fails it with strict: true and the elixirc option", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", warnings_as_errors: true"),
        "lib/orders.ex" => with_new_call()
      })

      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])

      assert {0, ["debt: Shop.Orders.tax/1 now calls" <> _ | _], _} = compile(dir)

      write(dir, %{".debt_ceiling.exs" => "[strict: true]"})
      assert {1, _, _} = compile(dir)
      assert {0, _, _} = compile(dir, ["--no-warnings-as-errors"])

      baseline(dir, [{@tag_row, 1}, {@total_row, 1}, {tax_row(), 1}])
      assert {0, [], _} = compile(dir)
    end

    test "a tag's own strict: false wins over the config's strict: true", %{tmp_dir: dir} do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", warnings_as_errors: true"),
        ".debt_ceiling.exs" => "[strict: true]",
        "lib/pricing.ex" => String.replace(@pricing, "debt: [", "debt: [strict: false, "),
        "lib/orders.ex" => with_new_call()
      })

      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])
      assert {0, ["debt: Shop.Orders.tax/1 now calls" <> _ | _], _} = compile(dir)
    end
  end

  describe "a build that lost a beam" do
    test "is reported, as Mix does not compile the file again", %{tmp_dir: dir} do
      shop(dir, %{"lib/orders.ex" => with_new_call()})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])
      assert {0, [_ | _], _} = compile(dir)

      File.rm!(Path.join(dir, "_build/dev/lib/shop/ebin/Elixir.Shop.Pricing.beam"))

      assert {0, [problem | _], output} = compile(dir)
      assert problem =~ "the calls in 1 file are not counted, as it has no current call record"
      assert problem =~ "lib/pricing.ex"
      refute output =~ "Compiling"

      assert {0, lines, _} = compile(dir, ["--force"])
      refute Enum.any?(lines, &(&1 =~ "no current call record"))
    end
  end

  describe "a project none of whose default paths exists" do
    test "is told so when a rule counts debt tags: lib became src", %{tmp_dir: dir} do
      write(dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, elixirc_paths: ["src"])),
        ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]",
        "src/pricing.ex" => @pricing,
        "src/orders.ex" => with_new_call()
      })

      assert {0, lines, _} = compile(dir)

      assert "debt: none of the default paths exists (lib): set paths: in .debt_ceiling.exs" in lines

      write(dir, %{
        ".debt_ceiling.exs" => ~s([paths: ["src"], rules: [debt_calls: [source: :debt_tags]]])
      })

      assert {0, lines, _} = compile(dir, ["--force"])
      refute Enum.any?(lines, &(&1 =~ "default paths"))
    end
  end

  describe "what mix debt_ceiling reports itself" do
    @not_a_source "debt: rule :x: String is not a source"

    test "a config error is printed once by the tasks, and by a plain compile", %{tmp_dir: dir} do
      shop(dir, %{".debt_ceiling.exs" => "[rules: [x: [source: String]]]"})

      assert {0, lines, _} = compile(dir)
      assert Enum.count(lines, &(&1 =~ @not_a_source)) == 1

      assert {0, lines, _} = compile(dir, ["--force", "--debt-quiet"])
      assert Enum.count(lines, &(&1 =~ @not_a_source)) == 0

      assert {output, 1} = mix(dir, ["debt_ceiling"])
      assert length(Regex.scan(~r/rule :x: String is not a source/, output)) == 1
    end

    test "none of the default paths is printed once by the tasks", %{tmp_dir: dir} do
      shop(dir, %{
        ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]",
        "src/pricing.ex" => @pricing
      })

      File.rm_rf!(Path.join(dir, "lib"))
      assert {0, lines, _} = compile(dir, ["--debt-quiet"])
      refute Enum.any?(lines, &(&1 =~ "default paths"))
    end
  end

  describe "an unreadable directory" do
    @tag :unreadable_dir
    test "is said, and nothing is judged, not even a crash of the compile", %{tmp_dir: dir} do
      shop(dir, %{"lib/sub/c.ex" => "defmodule Shop.C do\nend\n"})
      baseline(dir, [{@tag_row, 1}, {@total_row, 1}])
      assert {0, _, _} = compile(dir)
      File.chmod!(Path.join(dir, "lib/sub"), 0o000)
      on_exit(fn -> File.chmod(Path.join(dir, "lib/sub"), 0o755) end)

      write(dir, %{"lib/orders.ex" => with_new_call()})
      assert {0, [problem], _} = compile(dir)
      assert problem =~ "cannot read lib/sub: permission denied"
    end
  end

  describe "a project compiled without docs" do
    @no_docs "debt: docs are disabled for shop; debt tags cannot be read. Turn docs on in its " <>
               "elixirc_options for this environment, or comment out the :debt_tags rule in " <>
               ".debt_ceiling.exs"

    @config "[rules: [owed: [source: :debt_tags]]]"

    test "is told once per compile when a rule counts debt tags, and does not fail", %{
      tmp_dir: dir
    } do
      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", docs: false"),
        ".debt_ceiling.exs" => @config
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

      for config <- ["[]", "[strict: true]"] do
        write(dir, %{".debt_ceiling.exs" => config})
        assert {0, [@no_docs], _} = compile(dir, ["--warnings-as-errors"])
      end
    end

    test "is told the modules when only some have none", %{tmp_dir: dir} do
      shop(dir, %{".debt_ceiling.exs" => @config})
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
        "debt: the tag of Shop.Pricing.compute/2 (lib/pricing.ex:3) has problems: unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline",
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

      # A record that this version cannot read goes too.
      other = Calls.record_path(Path.join(dir, "_build/dev/debt_ceiling/calls"), "lib/other.ex")
      File.write!(other, :erlang.term_to_binary({:debt_ceiling_calls, 1, "0.0.0-other", :any}))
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
