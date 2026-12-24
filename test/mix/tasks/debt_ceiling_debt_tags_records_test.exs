defmodule Mix.Tasks.DebtCeiling.DebtTagsRecordsTest do
  # The call records that `mix debt_ceiling` counts by: what it does when they are missing, late or old.
  use DebtCeiling.Test.DebtTagsCase, async: true

  alias DebtCeiling.{Baseline, Calls}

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
            record = stored(path),
            record.file == "lib/orders.ex",
            do: {path, record}

      store(path, %{record | sha256: Calls.hash("other"), calls: :erlang.term_to_binary([])})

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
      assert output =~ "rose #{@round}: 2 (baseline 1): rounds twice."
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

    # The rule reads the calls only of files that call tagged code, after it has looked at the rest.
    test "with calls that cannot be read: one forced compile, and an error if that does not help",
         ctx do
      dir = ctx.tmp_dir
      path = Calls.record_path(calls_dir(dir), "lib/orders.ex")
      store(path, %{stored(path) | calls: "corrupt"})

      assert {0, output} = debt(dir)
      assert compiles(output) == 1
      assert output =~ "1 file has no current call record; compiling again with --force"
      assert rows(dir) == ctx.rows
      assert {0, output} = debt(dir)
      assert compiles(output) == 0

      # A compiler that breaks it again after each compile.
      breaking = """
      defmodule Mix.Tasks.Compile.Breaking do
        use Mix.Task.Compiler

        def run(_args) do
          path = "#{path}"
          stored = :erlang.binary_to_term(File.read!(path))
          broken = put_elem(stored, 3, %{elem(stored, 3) | calls: "corrupt"})
          File.write!(path, :erlang.term_to_binary(broken))
          {:noop, []}
        end
      end

      """

      mix_exs = String.replace(mix_exs(:shop), "[:debt_ceiling]", "[:breaking]")
      write(dir, %{"mix.exs" => breaking <> mix_exs})
      assert {1, output} = debt(dir)
      assert output =~ "error: 1 file still has no current call record after a forced compile"
      assert rows(dir) == ctx.rows
    end

    # As a compile that failed leaves it, when Mix does not compile the file again.
    test "incomplete, whatever compile came after it, count only once a forced one gives the same",
         ctx do
      dir = ctx.tmp_dir
      path = Calls.record_path(calls_dir(dir), "lib/orders.ex")
      record = stored(path)
      # Newer than any `mix` that reads it.
      later = System.os_time() + System.convert_time_unit(3600, :second, :native)
      calls = :erlang.term_to_binary([])
      store(path, %{record | complete: false, calls: calls, compiled_at: later})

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
            {:ok, record} -> elem(:erlang.binary_to_term(record), 3).complete == :rescued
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

    test "a module with an apply/3 and no debug info fails the rule, and says how to mend it",
         ctx do
      orders = """
      defmodule Shop.Orders do
        @compile {:debug_info, false}
        def total(x), do: apply(Shop.Pricing, :compute, [x, 2])
      end
      """

      invoices = """
      defmodule Shop.Invoices do
        @compile {:debug_info, false}
        def total(x), do: apply(Shop.Pricing, :compute, [x, 3])
      end
      """

      write(ctx.tmp_dir, %{"lib/orders.ex" => orders, "lib/invoices.ex" => invoices})

      assert {1, output} = debt(ctx.tmp_dir)

      # Every such module is named, not the first only.
      for module <- ["Shop.Orders", "Shop.Invoices"] do
        assert output =~
                 "#{module} uses apply/3 or Function.capture/3, and the module has no debug info"
      end

      assert output =~ "Compile with debug info"
      refute output =~ "bug in debt_ceiling"
      assert rows(ctx.tmp_dir) == ctx.rows
    end

    test "with the tracer's own errors fail the rule, naming the bug", ctx do
      # A compiler that writes an error into a record, as the tracer does when it fails on a call.
      broken = """
      defmodule Mix.Tasks.Compile.Broken do
        use Mix.Task.Compiler

        def run(_args) do
          for path <- Path.wildcard("_build/dev/debt_ceiling/calls/*.etf") do
            stored = :erlang.binary_to_term(File.read!(path))
            record = elem(stored, 3)
            broken = put_elem(stored, 3, %{record | errors: ["boom"]})

            if record.file == "lib/orders.ex",
              do: File.write!(path, :erlang.term_to_binary(broken))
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

  # The outline in a record's file.
  defp stored(path), do: path |> File.read!() |> :erlang.binary_to_term() |> elem(3)

  defp store(path, outline) do
    term = path |> File.read!() |> :erlang.binary_to_term() |> put_elem(3, outline)
    File.write!(path, :erlang.term_to_binary(term))
  end
end
