defmodule Mix.Tasks.DebtCeiling.DebtTagsTest do
  # `mix debt_ceiling` with a `:debt_tags` rule, on throwaway projects with a `mix` of their own.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.{Baseline, Calls}

  setup {DebtCeiling.Test.TmpDir, :unique}

  @pricing """
  defmodule Shop.Pricing do
    @doc debt: [reason: "pricing v1", instead: "Shop.Pricing.quote/2"]
    def compute(a, b \\\\ 1), do: a * b

    @doc debt: [reason: "rounds twice"]
    def round(a), do: a

    def quote(a, b), do: a * b
  end
  """

  @orders """
  defmodule Shop.Orders do
    def total(x), do: Shop.Pricing.compute(x, 2)
    def tax(x), do: Shop.Pricing.compute(x)
  end
  """

  @rule "[rules: [debt_calls: [source: :debt_tags]]]"

  @compute "Shop.Pricing.compute/2"
  @round "Shop.Pricing.round/1"
  @compute_tag {["lib/pricing.ex", "(tag)", @compute], 1}
  @round_tag {["lib/pricing.ex", "(tag)", @round], 1}
  @total {["lib/orders.ex", "Shop.Orders.total/1", @compute], 1}
  @tax {["lib/orders.ex", "Shop.Orders.tax/1", @compute], 1}

  defp shop(dir, files \\ %{}) do
    defaults = %{
      "mix.exs" => mix_exs(:shop),
      ".debt_ceiling.exs" => @rule,
      "lib/pricing.ex" => @pricing,
      "lib/orders.ex" => @orders,
      # A file without a module has a record too.
      "lib/empty.ex" => "# Nothing here.\n"
    }

    write(dir, Map.merge(defaults, files))
  end

  defp debt(dir, args \\ [], mix_env \\ nil), do: run(dir, ["debt_ceiling" | args], mix_env)

  defp run(dir, args, mix_env \\ nil) do
    {output, status} = mix(dir, args, mix_env)
    {status, output}
  end

  defp rows(dir) do
    {:ok, %Baseline{rows: rows}} = Baseline.read(dir, :debt_calls)
    rows
  end

  defp calls_dir(dir, env \\ "dev"), do: Path.join(dir, "_build/#{env}/debt_ceiling/calls")

  # A `mix.exs` with a tracer that comes before the package's and runs `code` at the `:stop` event of the
  # files whose name has `name` in it. The parallel compiler does not wait for that event, which writes
  # the record.
  defp late(name, code) do
    """
    defmodule Late do
      def trace(:stop, %{file: file}) do
        if Path.basename(file) =~ #{inspect(name)}, do: #{code}
        :ok
      end

      def trace(_event, _env), do: :ok

      def wait do
        if not File.exists?("go") do
          Process.sleep(20)
          wait()
        end
      end
    end

    """ <> String.replace(mix_exs(:shop), "tracers: [", "tracers: [Late, ")
  end

  # Compiles of the project itself, a forced one included.
  defp compiles(output), do: length(Regex.scan(~r/^Compiling \d+ files? \(\.ex\)/m, output))

  describe "counting" do
    test "seeds a ceiling for each callee, the tags' own rows included", %{tmp_dir: dir} do
      shop(dir)

      assert {0, output} = debt(dir)
      assert rows(dir) == Map.new([@compute_tag, @round_tag, @total, @tax])
      assert output =~ "new #{@compute}: 3"
      assert output =~ "new #{@round}: 1"
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (none -> 4). Commit this change."
      assert compiles(output) == 1

      assert {0, output} = debt(dir, ["--check"])
      assert compiles(output) == 0
    end

    test "a call moved from one tag to another fails, as does the first call of a tag", %{
      tmp_dir: dir
    } do
      shop(dir)
      assert {0, _} = debt(dir)
      before = rows(dir)

      write(dir, %{
        "lib/orders.ex" => """
        defmodule Shop.Orders do
          def total(x), do: Shop.Pricing.compute(x, 2)
          def tax(x), do: Shop.Pricing.round(x)
        end
        """
      })

      for args <- [[], ["--check"]] do
        assert {1, output} = debt(dir, args)
        assert output =~ "FAIL debt_calls: 4 (baseline 4)"
        assert output =~ "rose #{@round}: 2 (baseline 1)"
        assert output =~ "lib/orders.ex Shop.Orders.tax/1 #{@round}: 0 -> 1 (line 3)"
        assert rows(dir) == before
      end

      # An agreed rise.
      assert {0, _} = run(dir, ["debt_ceiling.update"])
      assert {0, _} = debt(dir, ["--check"])
    end

    test "a tag added later seeds its own ceiling and is listed", %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)

      write(dir, %{
        "lib/pricing.ex" =>
          String.replace(@pricing, "  def quote", "  @doc debt: [reason: \"v2\"]\n  def quote"),
        "lib/cart.ex" => """
        defmodule Shop.Cart do
          def price(x), do: Shop.Pricing.quote(x, 1)
        end
        """
      })

      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "no committed baseline for Shop.Pricing.quote/2"

      assert {0, output} = debt(dir)
      assert output =~ "new Shop.Pricing.quote/2: 2"
      assert rows(dir)[["lib/cart.ex", "Shop.Cart.price/1", "Shop.Pricing.quote/2"]] == 1
    end

    test "config tags and module tags count, a dependency's code too", %{tmp_dir: dir} do
      shop(dir, %{
        ".debt_ceiling.exs" => """
        [
          rules: [debt_calls: [source: :debt_tags]],
          debt_tags: [
            {URI, reason: "use Shop.URL"},
            {{Shop.Pricing, :compute, 1}, reason: "from the config"},
            {{Base, :encode16, 2}, reason: "never called"}
          ]
        ]
        """,
        "lib/link.ex" => """
        defmodule Shop.Link do
          @moduledoc debt: [reason: "old links"]
          def host(url), do: URI.parse(url).host
          def self_call(url), do: __MODULE__.host(url)
        end
        """
      })

      assert {0, _} = debt(dir)

      assert rows(dir) ==
               Map.new([
                 {[".debt_ceiling.exs", "(tag)", @compute], 1},
                 {[".debt_ceiling.exs", "(tag)", "Base.encode16/2"], 1},
                 {[".debt_ceiling.exs", "(tag)", "URI"], 1},
                 {["lib/link.ex", "(tag)", "Shop.Link"], 1},
                 {["lib/link.ex", "Shop.Link.host/1", "URI"], 1},
                 @round_tag,
                 @total,
                 @tax
               ])
    end

    test "count_macro_generated: false leaves out what a macro generates, as the compiler does",
         %{
           tmp_dir: dir
         } do
      shop(dir, %{
        "lib/orders.ex" => """
        defmodule Shop.Gen do
          defmacro price(x) do
            quote generated: true, do: Shop.Pricing.compute(unquote(x), 2)
          end
        end

        defmodule Shop.Orders do
          require Shop.Gen
          def total(x), do: Shop.Pricing.compute(x, 2)
          def tax(x), do: Shop.Gen.price(x)
        end
        """
      })

      assert {0, output} = debt(dir)
      assert rows(dir) == Map.new([@compute_tag, @round_tag, @total, @tax])
      assert output =~ "#{@compute} is tagged as debt (pricing v1) and has no ceiling yet: 2 call"

      File.rm!(Path.join(dir, ".debt_ceiling/debt_calls.txt"))
      config = "[rules: [debt_calls: [source: :debt_tags, count_macro_generated: false]]]"
      write(dir, %{".debt_ceiling.exs" => config})

      assert {0, output} = debt(dir)
      assert rows(dir) == Map.new([@compute_tag, @round_tag, @total])
      assert output =~ "#{@compute} is tagged as debt (pricing v1) and has no ceiling yet: 1 call"
    end

    test "the JSON report names the reason, the replacement and where a call is written", %{
      tmp_dir: dir
    } do
      shop(dir, %{
        "lib/orders.ex" => """
        defmodule Shop.Orders do
          def total(x), do: Shop.Pricing.compute(x, 2)
          @file "lib/orders.eex"
          def tax(x), do: Shop.Pricing.round(x)
        end
        """
      })

      assert {0, _} = run(dir, ["debt_ceiling.report", "--format", "json", "--out", "r.json"])
      %{"rules" => [rule]} = dir |> Path.join("r.json") |> File.read!() |> Jason.decode!()

      found =
        for %{"kind" => "debt_call"} = finding <- rule["findings"],
            do: {finding["file"], finding["line"], finding["message"]}

      assert Enum.sort(found) == [
               {"lib/orders.ex", 2,
                "calls #{@compute}, tagged as debt: pricing v1 (use Shop.Pricing.quote/2)"},
               {"lib/orders.ex", nil,
                "calls #{@round} (at lib/orders.eex:4), tagged as debt: rounds twice"}
             ]

      tags =
        for %{"kind" => "debt_tag"} = finding <- rule["findings"],
            do: {finding["file"], finding["message"]}

      assert Enum.sort(tags) == [
               {"lib/pricing.ex",
                "#{@compute} is tagged as debt: pricing v1 (use Shop.Pricing.quote/2)"},
               {"lib/pricing.ex", "#{@round} is tagged as debt: rounds twice"}
             ]
    end
  end

  describe "deadlines" do
    # `compute/2` has two calls, `round/1` none.
    defp due(compute, round \\ "") do
      @pricing
      |> String.replace("quote/2\"]", "quote/2\", #{compute}]")
      |> String.replace("rounds twice\"]", "rounds twice\"#{round}]")
    end

    defp report(output) do
      [_compile, report] =
        String.split(output, ~r/^(?=Overdue debt|ok|REVIEW|FAIL|Note)/m, parts: 2)

      report
    end

    test "a missed one is at the top of the report and fails nothing; the day itself is not missed",
         %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => due("until: ~D[2999-06-30]", ", until: ~D[2999-01-01]")})
      assert {0, output} = debt(dir, ["--today", "2998-12-31"])
      refute output =~ "was due"

      assert {0, output} = debt(dir, ["--check", "--today", "2999-06-30"])
      refute output =~ "Overdue"

      # Nobody calls `round/1`, so there is nothing overdue about it.
      for args <- [["--check"], []] do
        assert {0, output} = debt(dir, args ++ ["--today", "2999-07-12"])

        assert String.trim_trailing(report(output), "\n") <> "\n" == """
               Overdue debt
                 #{@compute} was due 2999-06-30 (12 days ago): pricing v1. 2 call sites in lib/orders.ex.

               ok debt_calls: 4 (baseline 4)
               """
      end
    end

    test "on_due: :fail fails the run whatever the tier, and no baseline is kept from falling", %{
      tmp_dir: dir
    } do
      failing =
        due("until: ~D[2020-01-31], on_due: :fail", ", until: ~D[2020-01-31], on_due: :fail")

      reviewed = "[rules: [debt_calls: [source: :debt_tags, tier: :reviewed, message: \"Ask.\"]]]"
      shop(dir, %{"lib/pricing.ex" => failing, ".debt_ceiling.exs" => reviewed})

      # The first run still writes the baseline.
      assert {1, output} = debt(dir)
      assert output =~ "Overdue debt\n  #{@compute} was due 2020-01-31 ("
      assert output =~ "FAIL debt_calls: 4\n"

      assert output =~
               "  note: #{@compute} (lib/pricing.ex:3) is overdue (on_due: :fail): remove its " <>
                 "calls or move until:\n"

      refute output =~ "Ask."
      refute output =~ "note: #{@round}"
      assert output =~ " in lib/orders.ex. Fails the run.\n"
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (none -> 4)"
      assert {1, _} = debt(dir, ["--check"])

      # One of the two calls is paid off.
      one = String.replace(@orders, ~r/  def tax.*\n/, "")
      write(dir, %{"lib/orders.ex" => one})
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "uncommitted fall in #{@compute}"
      assert {1, output} = debt(dir)
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (4 -> 3)"

      # An update records what it counts, and says that the deadline is still missed.
      write(dir, %{"lib/orders.ex" => @orders})
      assert {0, output} = run(dir, ["debt_ceiling.update"])
      assert output =~ "Overdue debt\n"
      assert output =~ "REVIEW debt_calls: 4"
      assert output =~ "note: #{@compute} (lib/pricing.ex:3) is overdue (on_due: :fail)"
      refute output =~ "Fails the run."
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (3 -> 4)"

      write(dir, %{"lib/orders.ex" => "defmodule Shop.Orders do\nend\n"})
      assert {0, output} = debt(dir)
      refute output =~ "Overdue"
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (4 -> 2)"
      assert {0, _} = debt(dir, ["--check"])
    end

    test "a tag's own on_due: wins over deadlines:, in both directions", %{tmp_dir: dir} do
      config = fn on_due, tag ->
        """
        [
          rules: [debt_calls: [source: :debt_tags]],
          deadlines: [on_due: #{on_due}],
          debt_tags: [{{Shop.Pricing, :quote, 2}, reason: "v2", until: ~D[2020-01-31]#{tag}}]
        ]
        """
      end

      shop(dir, %{
        "lib/pricing.ex" => due("until: ~D[2020-01-31], on_due: :warn"),
        "lib/cart.ex" => """
        defmodule Shop.Cart do
          def price(x), do: Shop.Pricing.quote(x, 1)
        end
        """
      })

      for {on_due, tag, status} <- [
            {":fail", ", on_due: :warn", 0},
            {":warn", ", on_due: :fail", 1}
          ] do
        write(dir, %{".debt_ceiling.exs" => config.(on_due, tag)})
        assert {^status, output} = debt(dir)
        assert output =~ "Shop.Pricing.quote/2 was due 2020-01-31"
        assert output =~ "#{@compute} was due 2020-01-31"
        refute output =~ "note: #{@compute}"

        assert output =~
                 "note: Shop.Pricing.quote/2 (.debt_ceiling.exs) is overdue (on_due: :fail)" ==
                 (status == 1)
      end

      assert {0, _} = run(dir, ["debt_ceiling.report", "--format", "json", "--out", "r.json"])

      today = Date.to_iso8601(Date.utc_today())

      assert %{
               "today" => ^today,
               "overdue" => [first, second],
               "rules" => [%{"status" => "fail"} = rule]
             } =
               dir |> Path.join("r.json") |> File.read!() |> Jason.decode!()

      assert %{"tag" => "Shop.Pricing.quote/2", "on_due" => "fail", "call_sites" => 1} = first
      assert %{"tag" => @compute, "on_due" => "warn", "files" => ["lib/orders.ex"]} = second
      assert %{"tag_file" => ".debt_ceiling.exs", "tag_line" => nil} = first
      assert %{"tag_file" => "lib/pricing.ex", "tag_line" => 3} = second

      # The findings are marked as well.
      marked =
        for %{"data" => %{"overdue" => overdue}} = finding <- rule["findings"],
            do: {finding["kind"], is_map(overdue) and Map.take(overdue, ["until", "set_in"])}

      due = %{"until" => "2020-01-31", "set_in" => "tag"}
      calls = List.duplicate({"debt_call", false}, 3)
      assert Enum.sort(marked) == calls ++ List.duplicate({"debt_tag", due}, 2)
    end

    test "a date that cannot be read is no pass, and fails with on_due: :fail", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => due(~s(until: "2020-01-31"), ~s(, until: "2020-01-31"))})

      note =
        "note: the tag of #{@compute} (lib/pricing.ex:3) has problems: until must be a Date"

      assert {0, output} = debt(dir)
      assert output =~ "REVIEW debt_calls: 4\n"
      assert output =~ note <> "\n"
      # Without a call it can be no missed deadline, but it is wrong all the same.
      assert output =~ "note: the tag of #{@round} (lib/pricing.ex:6) has problems: until must be"
      refute output =~ "Overdue"

      config = "[rules: [debt_calls: [source: :debt_tags]], deadlines: [on_due: :fail]]"
      write(dir, %{".debt_ceiling.exs" => config})
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "FAIL debt_calls: 4 (baseline 4)\n"

      assert output =~
               note <> "; with on_due: :fail, mix debt_ceiling fails until they are fixed\n"

      # Each of these was meant to be a deadline that fails.
      write(dir, %{".debt_ceiling.exs" => @rule})

      for {tag, status, problems} <- [
            {~s(untill: "2020-01-31", on_due: :fail), 1,
             "unknown key :untill; on_due does nothing without until"},
            {"on_due: :fail", 1, "on_due does nothing without until"},
            {"until: ~D[2020-01-31], ondue: :fail", 0, "unknown key :ondue"}
          ] do
        write(dir, %{"lib/pricing.ex" => due(tag)})
        assert {^status, output} = debt(dir)
        assert output =~ if(status == 1, do: "FAIL debt_calls", else: "REVIEW debt_calls")

        assert output =~
                 "note: the tag of #{@compute} (lib/pricing.ex:3) has problems: #{problems}"
      end

      write(dir, %{"lib/orders.ex" => "defmodule Shop.Orders do\nend\n"})
      assert {0, output} = debt(dir)
      assert output =~ "ok debt_calls: 2"
    end
  end

  describe "warnings as errors" do
    test "do not stop the update that records an agreed rise of a strict tag", %{tmp_dir: dir} do
      strict = String.replace(@pricing, "debt: [", "debt: [strict: true, ")

      shop(dir, %{
        "mix.exs" => mix_exs(:shop, "", ", warnings_as_errors: true"),
        "lib/pricing.ex" => strict
      })

      assert {0, _} = debt(dir)
      orders = String.replace(@orders, "compute(x)", "compute(x) + Shop.Pricing.round(x)")
      write(dir, %{"lib/orders.ex" => orders})

      assert {1, output} = run(dir, ["compile"])
      assert output =~ "1 new call of tagged code fails this compile"

      assert {1, output} = debt(dir)
      assert output =~ "FAIL debt_calls"
      assert {0, _} = run(dir, ["debt_ceiling.update"])

      # The forced compile takes the switch too.
      write(dir, %{
        "lib/orders.ex" => String.replace(orders, "x, 2)", "Shop.Pricing.round(x), 2)")
      })

      File.rm_rf!(calls_dir(dir))
      assert {0, _} = run(dir, ["debt_ceiling.update"])
      assert {0, _} = run(dir, ["compile"])
    end
  end

  describe "records" do
    setup %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)
      %{rows: rows(dir)}
    end

    test "gone or of other content: one forced compile, and the same count",
         %{tmp_dir: dir} = ctx do
      File.rm_rf!(calls_dir(dir))
      assert {0, output} = debt(dir, ["--check"])
      assert compiles(output) == 1
      assert output =~ "3 files have no current call record; compiling again with --force"

      [{path, record}] =
        for path <- Path.wildcard(calls_dir(dir) <> "/*.etf"),
            record = :erlang.binary_to_term(File.read!(path)),
            record.file == "lib/orders.ex",
            do: {path, record}

      old = %{record | sha256: Calls.hash("other"), calls: []}
      File.write!(path, :erlang.term_to_binary(old))

      assert {0, output} = debt(dir)
      assert compiles(output) == 1
      assert output =~ "1 file has no current call record"
      assert rows(dir) == ctx.rows

      assert {0, output} = debt(dir)
      assert compiles(output) == 0
    end

    test "never written: the tracer's absence is an error, not a count of zero", ctx do
      dir = ctx.tmp_dir
      no_tracer = String.replace(mix_exs(:shop), "tracers: [DebtCeiling.Tracer]", "")
      write(dir, %{"mix.exs" => no_tracer, "lib/new.ex" => "defmodule Shop.New do\nend\n"})

      for args <- [[], ["--check"]] do
        assert {1, output} = debt(dir, args)
        assert output =~ "FAIL debt_calls: error"

        assert output =~
                 "error: call records are missing for 4 files (lib/empty.ex, lib/new.ex, " <>
                   "lib/orders.ex and 1 more); is DebtCeiling.Tracer in elixirc_options[:tracers] " <>
                   "for this environment (dev)?"

        refute output =~ "compiling again"
      end

      assert rows(dir) == ctx.rows
    end

    test "of a tracer that is gone match files whose calls changed: an error too", ctx do
      dir = ctx.tmp_dir

      write(dir, %{
        "lib/view.ex" => """
        defmodule Shop.View do
          require EEx
          EEx.function_from_file(:def, :page, "lib/page.eex", [])
        end
        """,
        "lib/page.eex" => "<%= Shop.Pricing.round(1) %>"
      })

      assert {0, _} = run(dir, ["debt_ceiling.update"])
      rows = rows(dir)
      assert rows[["lib/view.ex", "Shop.View.page/0", @round]] == 1

      page = "<%= Shop.Pricing.round(1) %><%= Shop.Pricing.round(2) %>"
      no_tracer = String.replace(mix_exs(:shop), "tracers: [DebtCeiling.Tracer]", "")
      write(dir, %{"mix.exs" => no_tracer, "lib/page.eex" => page})
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "is DebtCeiling.Tracer in elixirc_options[:tracers]"

      # Set for the whole VM instead, it counts.
      vm = "Code.put_compiler_option(:tracers, [DebtCeiling.Tracer])\n\n"
      write(dir, %{"mix.exs" => vm <> no_tracer})
      File.rm_rf!(Path.join(dir, "_build"))
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "rose #{@round}: 3 (baseline 2)"
      assert rows(dir) == rows
    end

    test "of a compile that only warnings failed are kept", ctx do
      unused = "defmodule Shop.Unused do\n  def a(x), do: (y = 1; x)\nend\n"
      write(ctx.tmp_dir, %{"lib/unused.ex" => unused})

      # From Elixir 1.18, Mix has kept the compile, and compiles nothing the next time.
      assert {1, output} = run(ctx.tmp_dir, ["compile", "--warnings-as-errors"])
      assert output =~ "variable \"y\" is unused"

      assert {0, output} = run(ctx.tmp_dir, ["compile"])
      refute output =~ "no current call record"
      assert {0, output} = debt(ctx.tmp_dir, ["--check"])
      assert compiles(output) == 0
    end

    test "incomplete after a compile that succeeded: they are all there is", ctx do
      write(ctx.tmp_dir, %{
        "lib/rescued.ex" => """
        try do
          defmodule Shop.Broken do
            def price(x), do: Shop.Pricing.round(x)
            raise "no"
          end
        rescue
          _ -> :ok
        end
        """
      })

      rows = Map.put(ctx.rows, ["lib/rescued.ex", "Shop.Broken.price/1", @round], 1)

      for compiles <- [1, 0] do
        assert {0, output} = run(ctx.tmp_dir, ["debt_ceiling.update"])
        assert compiles(output) == compiles
        assert rows(ctx.tmp_dir) == rows
      end

      # Mix tells the tracer nothing when an alias runs the Elixir compiler itself. A forced compile then
      # shows that there is no more to have: once for each version of the file, and for all rules. The
      # `:debt_ceiling` compiler is not needed.
      write(ctx.tmp_dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, aliases: [compile: ["compile.elixir"]])),
        ".debt_ceiling.exs" =>
          "[rules: [debt_calls: [source: :debt_tags], again: [source: :debt_tags]]]"
      })

      File.rm_rf!(Path.join(ctx.tmp_dir, "_build"))

      for compiles <- [2, 0] do
        assert {0, output} = run(ctx.tmp_dir, ["debt_ceiling.update"])
        assert compiles(output) == compiles
        assert rows(ctx.tmp_dir) == rows
        assert {:ok, %{rows: ^rows}} = Baseline.read(ctx.tmp_dir, :again)
      end

      # An alias that drops `--force` proves nothing about the file.
      alias = ", aliases: [compile: fn _args -> Mix.Task.run(\"compile.elixir\", []) end]"
      write(ctx.tmp_dir, %{"mix.exs" => mix_exs(:shop, alias)})
      File.rm_rf!(Path.join(ctx.tmp_dir, "_build"))
      assert {1, output} = run(ctx.tmp_dir, ["debt_ceiling.update"])

      assert output =~
               "error: 1 file still has no current call record after a forced compile (lib/rescued.ex)"

      assert rows(ctx.tmp_dir) == rows
    end

    # As a compile that failed leaves it, when Mix does not compile the file again.
    test "incomplete, whatever compile came after it, count only once a forced one gives the same",
         ctx do
      dir = ctx.tmp_dir
      path = Calls.record_path(calls_dir(dir), "lib/orders.ex")
      record = :erlang.binary_to_term(File.read!(path))
      # Newer than any `mix` that reads it.
      later = System.os_time() + System.convert_time_unit(3600, :second, :native)
      left = %{record | complete: false, calls: [], compiled_at: later}
      File.write!(path, :erlang.term_to_binary(left))

      assert {0, _} = run(dir, ["compile"])
      assert {0, output} = debt(dir)
      assert output =~ "1 file has no current call record; compiling again with --force"
      assert rows(dir) == ctx.rows
    end

    # The parallel compiler can be done before the file's `:stop` event, which writes the record.
    test "written after the compile has ended get its result too", ctx do
      write(ctx.tmp_dir, %{
        "mix.exs" => late("rescued.ex", "Process.sleep(150)"),
        "lib/rescued.ex" => """
        try do
          defmodule Shop.Broken do
            def price(x), do: Shop.Pricing.round(x)
            raise "no"
          end
        rescue
          _ -> :ok
        end
        """
      })

      assert {0, output} = run(ctx.tmp_dir, ["debt_ceiling.update"])
      assert compiles(output) == 1
      assert rows(ctx.tmp_dir)[["lib/rescued.ex", "Shop.Broken.price/1", @round]] == 1
    end

    test "are written before Mix ends", ctx do
      dir = ctx.tmp_dir
      unused = "defmodule Shop.Unused do\n  def a(x), do: (y = 1; x)\nend\n"
      mix_exs = late("unused.ex", "Process.sleep(150)")
      write(dir, %{"mix.exs" => mix_exs, "lib/unused.ex" => unused})

      # Mix ends at once when a compile fails. From Elixir 1.18 it has kept this one, so nothing compiles
      # the file again.
      assert {1, _} = run(dir, ["compile", "--warnings-as-errors"])
      assert {0, output} = run(dir, ["compile"])
      refute output =~ "no current call record"

      # And after a compile without the `:debt_ceiling` compiler, which waits for a missing record.
      write(dir, %{"mix.exs" => String.replace(mix_exs, "[:debt_ceiling]", "[]")})
      assert {0, _} = run(dir, ["compile", "--force"])
      assert {0, output} = debt(dir, ["--check"])
      assert compiles(output) == 0
    end

    test "that do not come hold a compile up for a moment only, and get its result later", ctx do
      dir = ctx.tmp_dir

      slow =
        for n <- 1..20, into: %{} do
          # Rescues the failure of its module, so that its record needs the result.
          {"lib/slow#{n}.ex",
           """
           try do
             defmodule Shop.Slow#{n}, do: raise("no")
           rescue
             _ -> :ok
           end
           """}
        end

      write(dir, slow)

      write(dir, %{
        "mix.exs" => late("slow", "Late.wait()"),
        "late.exs" => """
        path = fn n ->
          name = Base.encode16(:crypto.hash(:sha256, "lib/slow\#{n}.ex"), case: :lower)
          "_build/dev/debt_ceiling/calls/\#{name}.etf"
        end

        rescued? = fn n ->
          case File.read(path.(n)) do
            {:ok, record} -> :erlang.binary_to_term(record).complete == :rescued
            {:error, _} -> false
          end
        end

        {time, {:ok, _}} = :timer.tc(fn -> Mix.Task.run("compile", ["--return-errors"]) end)
        IO.puts("records: \#{Enum.count(1..20, &File.exists?(path.(&1)))}")
        IO.puts("seconds: \#{div(time, 1_000_000)}")
        File.write!("go", "")

        Enum.find(1..500, fn _ ->
          Process.sleep(20)
          Enum.all?(1..20, rescued?)
        end) || raise "not all records have the result"

        IO.puts("all have the result")
        """
      })

      assert {0, output} = run(dir, ["run", "--no-compile", "--no-start", "late.exs"])
      assert output =~ "records: 0"
      # A second for each file would be 20.
      assert [_, seconds] = Regex.run(~r/seconds: (\d+)/, output)
      assert String.to_integer(seconds) < 12
      assert output =~ "all have the result"
    end

    # This can fail only on Elixir 1.17 and 1.18, where Mix does not compile the files again.
    test "of a failed compile are gone, also those that look complete", ctx do
      dir = ctx.tmp_dir

      gen = fn price, check ->
        """
        defmodule Shop.Gen do
          defmacro price(x), do: #{price}
          defmacro check, do: #{check}
        end
        """
      end

      good = gen.("quote(do: Shop.Pricing.round(unquote(x)))", ":ok")

      write(dir, %{
        ".debt_ceiling.exs" =>
          ~s([rules: [debt_calls: [source: :debt_tags, exclude: ["lib/gen.ex"]]]]),
        "lib/gen.ex" => good,
        # Compiles, with fewer calls, before the next file fails.
        "lib/user.ex" => """
        defmodule Shop.User do
          require Shop.Gen
          def a(x), do: Shop.Gen.price(x)
        end
        """,
        # Fails between its modules.
        "lib/two.ex" => """
        defmodule Shop.One do
          def a(x), do: Shop.User.a(x)
        end

        require Shop.User
        require Shop.Gen
        Shop.Gen.check()

        defmodule Shop.Two do
          def b(x), do: Shop.Pricing.round(x)
        end
        """
      })

      # Mix does not take a file of this very second for unchanged.
      old = System.os_time(:second) - 60
      touch = fn -> File.touch!(Path.join(dir, "lib/gen.ex"), old) end
      touch.()
      for file <- ["lib/user.ex", "lib/two.ex"], do: File.touch!(Path.join(dir, file), old)

      assert {0, _} = run(dir, ["debt_ceiling.update"])
      rows = rows(dir)
      assert map_size(rows) == map_size(ctx.rows) + 2

      write(dir, %{"lib/gen.ex" => gen.("x", "raise(\"half-typed\")")})
      assert {1, output} = run(dir, ["compile"])
      assert output =~ "half-typed"

      write(dir, %{"lib/gen.ex" => good})
      touch.()
      assert {0, _} = debt(dir)
      assert rows(dir) == rows
    end

    # Mix 1.17 and 1.18 do not compile `lib/cart.ex` again.
    test "left by a failed compile whose cause was put back with its old mtime count in full",
         ctx do
      dir = ctx.tmp_dir

      write(dir, %{
        # The record of `lib/gen.ex` is gone after this, which would force a compile if it were counted.
        ".debt_ceiling.exs" =>
          ~s([rules: [debt_calls: [source: :debt_tags, exclude: ["lib/gen.ex"]]]]),
        "lib/gen.ex" => """
        defmodule Shop.Gen do
          defmacro price(x), do: x
        end
        """,
        "lib/cart.ex" => """
        defmodule Shop.Cart do
          require Shop.Gen
          def a(x), do: Shop.Pricing.round(x)
          def price(x), do: Shop.Gen.price(x)
          def b(x), do: Shop.Pricing.round(x)
        end
        """,
        "undo.exs" => """
        compile = fn ->
          Mix.Task.clear()
          elem(Mix.Task.run("compile", ["--return-errors"]), 0)
        end

        good = File.read!("lib/gen.ex")
        mtime = File.stat!("lib/gen.ex").mtime
        Process.sleep(1100)
        File.write!("lib/gen.ex", String.replace(good, "do: x", "do: raise(\\"half-typed\\")"))
        :error = compile.()
        File.write!("lib/gen.ex", good)
        File.touch!("lib/gen.ex", mtime)
        IO.inspect(compile.(), label: "undone")
        """
      })

      # Mix does not take a file of this very second for unchanged.
      for file <- ["lib/gen.ex", "lib/cart.ex"],
          do: File.touch!(Path.join(dir, file), System.os_time(:second) - 60)

      assert {0, _} = run(dir, ["debt_ceiling.update"])
      rows = rows(dir)
      assert map_size(rows) == map_size(ctx.rows) + 2

      assert {0, output} = run(dir, ["run", "--no-start", "undo.exs"])
      assert output =~ "undone: "
      assert {0, _} = debt(dir)
      assert rows(dir) == rows
    end

    # A code reloader runs `compile.elixir` directly, and Mix then keeps the tracer's callbacks for the next
    # full compile in the VM. This can fail only on Elixir 1.17 and 1.18, where that compile leaves
    # `lib/cart.ex` alone.
    test "of a failed compile.elixir do not get the result of a later compile", ctx do
      dir = ctx.tmp_dir

      write(dir, %{
        # A missing record of `lib/gen.ex` would force a compile.
        ".debt_ceiling.exs" =>
          ~s([rules: [debt_calls: [source: :debt_tags, exclude: ["lib/gen.ex"]]]]),
        "lib/gen.ex" => """
        defmodule Shop.Gen do
          defmacro price(x), do: x
        end
        """,
        "lib/cart.ex" => """
        defmodule Shop.Cart do
          require Shop.Gen
          def a(x), do: Shop.Pricing.round(x)
          def price(x), do: Shop.Gen.price(x)
          def b(x), do: Shop.Pricing.round(x)
        end
        """,
        "reload.exs" => """
        good = File.read!("lib/gen.ex")
        mtime = File.stat!("lib/gen.ex").mtime
        File.write!("lib/gen.ex", String.replace(good, "do: x", "do: raise(\\"half-typed\\")"))
        Mix.Task.clear()
        {:error, _} = Mix.Task.run("compile.elixir", ["--return-errors"])

        File.write!("lib/gen.ex", good)
        File.touch!("lib/gen.ex", mtime)
        File.write!("lib/more.ex", "defmodule Shop.More, do: def(a, do: 1)")
        # Mix gives the time of a compile in seconds.
        Process.sleep(1100)
        Mix.Task.clear()
        {:ok, _} = Mix.Task.run("compile", ["--return-errors"])
        IO.puts("reloaded")
        """
      })

      # Mix does not take a file of this very second for unchanged.
      for file <- ["lib/gen.ex", "lib/cart.ex"],
          do: File.touch!(Path.join(dir, file), System.os_time(:second) - 60)

      assert {0, _} = run(dir, ["debt_ceiling.update"])
      rows = rows(dir)
      assert map_size(rows) == map_size(ctx.rows) + 2

      assert {0, output} = run(dir, ["run", "--no-start", "reload.exs"])
      assert output =~ "reloaded"
      assert {0, _} = debt(dir)
      assert rows(dir) == rows
    end

    test "with the tracer's own errors fail the rule, naming the bug", ctx do
      # A compiler that writes an error into a record, as the tracer does when it fails on a call.
      broken = """
      defmodule Mix.Tasks.Compile.Broken do
        use Mix.Task.Compiler

        def run(_args) do
          for path <- Path.wildcard("_build/dev/debt_ceiling/calls/*.etf") do
            record = :erlang.binary_to_term(File.read!(path))

            if record.file == "lib/orders.ex",
              do: File.write!(path, :erlang.term_to_binary(%{record | errors: ["boom"]}))
          end

          {:noop, []}
        end
      end

      """

      mix_exs = String.replace(mix_exs(:shop), "[:debt_ceiling]", "[:broken]")
      write(ctx.tmp_dir, %{"mix.exs" => broken <> mix_exs})

      assert {1, output} = debt(ctx.tmp_dir)

      assert output =~
               "error: DebtCeiling.Tracer failed on some calls in 1 file (lib/orders.ex), so they " <>
                 "cannot be counted: boom. This is a bug in debt_ceiling: please report it"

      assert rows(ctx.tmp_dir) == ctx.rows
    end
  end

  describe "a compile that fails" do
    @failed "the project does not compile (see the errors above), so its calls cannot be counted"

    test "stops the task before any rule runs, whatever the tier", %{tmp_dir: dir} do
      shop(dir, %{
        ".debt_ceiling.exs" => """
        [
          rules: [
            sleeps: [pattern: {:call, Process, :sleep}],
            debt_calls: [source: :debt_tags, tier: :reviewed],
            # Without the file that fails, nothing shows but the compile.
            pricing: [source: :debt_tags, tier: :advisory, paths: ["lib/pricing.ex"]]
          ]
        ]
        """,
        "lib/orders.ex" => "defmodule Shop.Orders do\n  def total(x), do: y\nend\n"
      })

      for args <- [
            ["debt_ceiling"],
            ["debt_ceiling", "--check"],
            ["debt_ceiling", "--rule", "pricing"],
            ["debt_ceiling.update"],
            ["debt_ceiling.report"]
          ] do
        assert {1, output} = run(dir, args)
        assert output =~ "undefined variable \"y\""
        assert output =~ @failed
        assert compiles(output) == 1
        refute output =~ "sleeps"
        refute File.exists?(Path.join(dir, ".debt_ceiling"))
      end

      # A rule that reads files only does not need it.
      assert {0, output} = debt(dir, ["--rule", "sleeps"])
      assert compiles(output) == 0
    end

    # An alias returns the result of its last step, whatever became of the compile.
    test "is seen when it is forced and compile is an alias", %{tmp_dir: dir} do
      aliases = ~s(, aliases: [compile: ["compile", fn _ -> :ok end]])

      shop(dir, %{
        "mix.exs" => mix_exs(:shop, aliases),
        # A forced compile that fails is no count that a tier could let pass.
        ".debt_ceiling.exs" => """
        [
          rules: [
            debt_calls: [source: :debt_tags, tier: :advisory],
            again: [source: :debt_tags, tier: :reviewed],
            sleeps: [pattern: {:call, Process, :sleep}]
          ]
        ]
        """,
        "lib/orders.ex" => """
        defmodule Shop.Orders do
          def total(x), do: Shop.Pricing.compute(x, 2)
          if File.exists?("FLAG"), do: raise("flag")
          def tax(x), do: Shop.Pricing.compute(x)
        end
        """
      })

      assert {0, _} = debt(dir)
      before = rows(dir)
      assert map_size(before) == 4

      for args <- [["debt_ceiling"], ["debt_ceiling", "--check"], ["debt_ceiling.update"]] do
        # The project is up to date, so only the forced compile runs, and fails.
        File.rm_rf!(calls_dir(dir))
        File.write!(Path.join(dir, "FLAG"), "")

        assert {1, output} = run(dir, args)
        assert output =~ "FAIL debt_calls: error\n  error: #{@failed}"
        assert output =~ "FAIL again: error\n  error: #{@failed}"
        assert output =~ "ok sleeps: 0"
        assert compiles(output) == 1
        assert rows(dir) == before

        # What the failed compile left behind is not taken for the file's calls.
        File.rm!(Path.join(dir, "FLAG"))
        assert {0, _} = debt(dir, ["--check"])
      end
    end
  end

  describe "where the rule comes from does not matter" do
    setup %{tmp_dir: dir} do
      shop(dir, %{
        ".debt_ceiling.exs" => """
        {rules, _} = Code.eval_file("config/debt_rules.exs")
        [rules: rules]
        """,
        # `lib/gen.ex` is not counted.
        "config/debt_rules.exs" =>
          ~s([debt_calls: [source: :debt_tags, paths: ["lib/shop", "lib/orders.ex"]]]),
        "lib/gen.ex" => """
        defmodule Shop.Gen do
          defmacro price(x), do: x
        end
        """,
        "lib/shop/cart.ex" => """
        defmodule Shop.Cart do
          require Shop.Gen
          def price(x), do: Shop.Gen.price(x)
        end
        """
      })

      :ok
    end

    test "a config that evaluates another file is compiled for", %{tmp_dir: dir} do
      assert {0, _} = debt(dir)
      before = rows(dir)

      # Only the macro's file changes; the call it adds is in another.
      write(dir, %{
        "lib/gen.ex" => """
        defmodule Shop.Gen do
          defmacro price(x), do: quote(do: Shop.Pricing.round(unquote(x)))
        end
        """
      })

      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "lib/shop/cart.ex Shop.Cart.price/1 #{@round}: 0 -> 1"
      assert rows(dir) == before
    end

    test "the runner compiles without the tasks", %{tmp_dir: dir} do
      # `--no-compile`, or `mix run` would do it.
      code =
        ~S|{:ok, r} = DebtCeiling.Runner.run(File.cwd!()); IO.inspect(hd(r.outcomes).total, label: "total")|

      assert {0, output} = run(dir, ["run", "--no-compile", "--no-start", "-e", code])
      assert compiles(output) == 1
      refute output =~ "compiling again"
      assert output =~ "total: 4"
    end
  end

  test "a file that the compile generates counts on a fresh checkout, for the rules before too",
       %{
         tmp_dir: dir
       } do
    generator = """
    defmodule Mix.Tasks.Compile.Generated do
      use Mix.Task.Compiler

      def run(_args) do
        File.write!("lib/generated.ex", "defmodule Shop.Generated do\\n  def a, do: Shop.Pricing.round(1)\\nend\\n")
        {:ok, []}
      end
    end

    """

    mix_exs =
      String.replace(mix_exs(:shop), "Mix.compilers() ++", "[:generated] ++ Mix.compilers() ++")

    shop(dir, %{
      "mix.exs" => generator <> mix_exs,
      # Not named in the config itself.
      "rules.exs" =>
        "[rounds: [pattern: {:call, Shop.Pricing, :round}], debt_calls: [source: :debt_tags]]",
      ".debt_ceiling.exs" => "[rules: elem(Code.eval_file(\"rules.exs\"), 0)]"
    })

    assert {0, _} = debt(dir)
    assert rows(dir)[["lib/generated.ex", "Shop.Generated.a/0", @round]] == 1
    assert {:ok, %{rows: rounds}} = Baseline.read(dir, :rounds)
    assert rounds == %{["lib/generated.ex"] => 1}
  end

  test "a .exs file named by the rule is an error, those in its directories a note", %{
    tmp_dir: dir
  } do
    rule = &"[rules: [debt_calls: [source: :debt_tags, paths: #{inspect(&1)}]]]"

    shop(dir, %{
      ".debt_ceiling.exs" => rule.(["lib", "test/shop_test.exs"]),
      "test/shop_test.exs" => "Shop.Pricing.round(1)\n",
      "test/test_helper.exs" => ""
    })

    assert {1, output} = debt(dir)

    assert output =~
             "error: test/shop_test.exs is not compiled by Mix, so the calls in it are not recorded. " <>
               "Remove it from the rule's paths: list."

    # Before the rules run, and not again.
    assert compiles(output) == 1

    write(dir, %{".debt_ceiling.exs" => rule.(["lib", "test"])})
    assert {0, output} = debt(dir)
    assert output =~ "note: 2 .exs files are not counted, as Mix does not compile them"
    assert map_size(rows(dir)) == 4

    # Named in the config's paths, it may be there for another rule.
    config = ~s([paths: ["lib", "test/shop_test.exs"], rules: [debt_calls: [source: :debt_tags]]])
    write(dir, %{".debt_ceiling.exs" => config})
    assert {0, output} = debt(dir, ["--check"])
    assert output =~ "note: 1 .exs file is not counted, as Mix does not compile it"
  end

  test "a config tag on a function that is not there is reported, and by the compiler", %{
    tmp_dir: dir
  } do
    shop(dir, %{
      ".debt_ceiling.exs" => """
      [
        rules: [debt_calls: [source: :debt_tags]],
        debt_tags: [
          {{Shop.Pricing, :comput, 2}, reason: "a typo"},
          {{Shop.Pricing, :compute, 1}, reason: "is there"},
          {{URI, :pars, 1}, reason: "a typo"},
          {{Not.Here, :f, 1}, reason: "cannot tell"}
        ]
      ]
      """
    })

    text = fn function ->
      "debt_tags: the tag on #{function} counts no calls, as the module has no such public " <>
        "function or macro"
    end

    assert {0, output} = debt(dir)

    for function <- ["Shop.Pricing.comput/2", "URI.pars/1"] do
      assert output =~ "note: #{text.(function)}"
      assert output =~ "debt: #{text.(function)}"
    end

    assert length(String.split(output, "counts no calls")) == 5
  end

  test "a file this environment does not compile is named with the remedy, and nothing is compiled again",
       %{tmp_dir: dir} do
    shop(dir, %{
      "mix.exs" =>
        mix_exs(
          :shop,
          ~s|, elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"])|
        ),
      ".debt_ceiling.exs" =>
        ~s([paths: ["lib", "test"], rules: [debt_calls: [source: :debt_tags]]]),
      "test/support/factory.ex" => """
      defmodule Shop.Factory do
        def order, do: Shop.Pricing.round(1)
      end
      """,
      # Never compiled by Mix, so not counted.
      "test/shop_test.exs" => "Shop.Pricing.round(1)\n"
    })

    assert {1, output} = debt(dir)
    assert compiles(output) == 1

    assert output =~
             "error: 1 file of this rule is not compiled in this environment (dev), so its calls " <>
               "cannot be counted: test/support/factory.ex. Run this in the environment that " <>
               "compiles it (MIX_ENV=test, say), or leave it out with paths: or exclude:."

    refute output =~ "DebtCeiling.Tracer"

    assert {0, _} = debt(dir, [], "test")

    assert %{["test/support/factory.ex", "Shop.Factory.order/0", @round] => 1} = rows(dir)
    assert map_size(rows(dir)) == 5
  end

  test "a project without docs fails, also without the compiler", %{tmp_dir: dir} do
    mix_exs = mix_exs(:shop, "", ", docs: false")
    shop(dir, %{"mix.exs" => mix_exs})
    assert {1, output} = debt(dir)
    assert output =~ "docs are disabled for shop; debt tags cannot be read"

    write(dir, %{"mix.exs" => String.replace(mix_exs, "[:debt_ceiling]", "[]")})
    assert {1, output} = debt(dir)
    assert output =~ "error: docs are disabled for shop; debt tags cannot be read"
  end
end
