defmodule Mix.Tasks.DebtCeiling.DebtTagsFailedCompileTest do
  # `mix debt_ceiling` when a compile fails, or failed before.
  use DebtCeiling.Test.DebtTagsCase, async: true

  describe "records" do
    setup %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)
      %{rows: rows(dir)}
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
end
