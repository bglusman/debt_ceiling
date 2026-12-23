defmodule Mix.Tasks.Compile.DebtCeilingTest do
  # Which calls the compiler counts as known, new or overdue, and what it prints.
  use DebtCeiling.Test.CompilerCase, async: true

  # The debt rule's source, defined by the config itself when the package has none of that name.
  @hard_rule """
  unless Code.ensure_loaded?(DebtCeiling.Sources.DebtTags) do
    defmodule DebtCeiling.Sources.DebtTags do
      def findings(_ctx, _opts), do: {:ok, []}
    end
  end

  [rules: [owed: [source: DebtCeiling.Sources.DebtTags, policy: :ceiling]]]
  """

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
      baseline(dir, [{@tag_row, 0}, {@total_row, 1}], :owed)

      assert {0, lines, _} = compile(dir)
      assert lines == ["debt: 1 known call site of tagged code in files just compiled"]

      # Nothing was compiled, so there is nothing to sum up.
      assert {0, [], _} = compile(dir)

      write(dir, %{"lib/orders.ex" => with_new_call()})

      warning = """
      debt: Shop.Orders.tax/1 now calls Shop.Pricing.compute/2 (pricing v1, due 2999-06-30).
        Use Shop.Pricing.quote/2. This raises its ceiling 1 -> 2; CI refuses the rise.\
      """

      assert {0, [^warning, "debt: 1 known call site" <> _], _} = compile(dir)
      assert {0, [^warning], _} = compile(dir)

      write(dir, %{"lib/orders.ex" => @orders})
      assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
    end

    test "a hard rule's allow_rise: is said when it covers the new total, and not above it", %{
      tmp_dir: dir
    } do
      rule = fn to ->
        String.replace(
          @hard_rule,
          "policy: :ceiling]",
          ~s(policy: :ceiling, allow_rise: [to: #{to}, reason: "tenant migration"]])
        )
      end

      shop(dir, %{".debt_ceiling.exs" => rule.(2), "lib/orders.ex" => with_new_call()})
      baseline(dir, [{@tag_row, 0}, {@total_row, 1}], :owed)

      assert {0, [line, _], _} = compile(dir)

      assert line =~
               "This raises its ceiling 1 -> 2; CI allows the rise, as the total stays within the 2 that"

      refute line =~ "refuses"

      # One more than `to`.
      write(dir, %{".debt_ceiling.exs" => rule.(1)})
      assert {0, [line], _} = compile(dir)

      assert line =~
               "This raises its ceiling 1 -> 2; CI refuses the rise: the total would be 2, above the 1 that allow_rise allows."
    end

    test "a compile one of the package's tasks started leaves the report to say it", %{
      tmp_dir: dir
    } do
      shop(dir, %{".debt_ceiling.exs" => @hard_rule, "lib/orders.ex" => with_new_call()})
      baseline(dir, [{@tag_row, 0}, {@total_row, 1}], :owed)

      # The task's own report lists the new call, the tag without a ceiling and an overdue tag.
      assert {0, ["debt: 1 known call site" <> _], output} = compile(dir, ["--debt-quiet"])
      refute output =~ "now calls"

      write(dir, %{
        "lib/pricing.ex" => String.replace(@pricing, "2999-06-30", "2020-01-31"),
        ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]"
      })

      File.rm_rf!(Path.join(dir, ".debt_ceiling"))
      assert {0, lines, _} = compile(dir, ["--debt-quiet", "--force"])
      refute Enum.any?(lines, &(&1 =~ "no ceiling yet" or &1 =~ "overdue since"))

      # A plain compile still says it.
      assert {0, lines, _} = compile(dir, ["--force"])
      assert Enum.any?(lines, &(&1 =~ "no ceiling yet"))
      assert Enum.any?(lines, &(&1 =~ "overdue since"))
    end

    test "a compile a task started still fails, and says why, for a new strict call", %{
      tmp_dir: dir
    } do
      shop(dir, %{
        "lib/pricing.ex" => strict(@pricing),
        "lib/orders.ex" => with_new_call()
      })

      baseline(dir, [{@tag_row, 0}, {@total_row, 1}])

      assert {1, lines, _} = compile(dir, ["--debt-quiet", "--warnings-as-errors"])
      assert Enum.any?(lines, &(&1 =~ "fails this compile"))
    end

    test "a renamed caller keeps the ceiling", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => strict(@pricing)})
      renamed = ["lib/orders.ex", "Shop.Orders.before/1", "Shop.Pricing.compute/2"]
      baseline(dir, [{@tag_row, 0}, {renamed, 1}])

      # Not even a strict tag fails the compile for it.
      assert {0, [line], _} = compile(dir, ["--warnings-as-errors"])
      assert line =~ "debt: Shop.Orders.total/1 now calls Shop.Pricing.compute/2 ("

      assert line =~
               "Its ceiling of 1 holds; run mix debt_ceiling to update .debt_ceiling/debt_calls"
    end

    test "a tag without a ceiling gets one message for all its calls and never fails", %{
      tmp_dir: dir
    } do
      shop(dir, %{"lib/pricing.ex" => strict(@pricing), "lib/orders.ex" => with_new_call()})

      assert {0, [line], _} = compile(dir, ["--warnings-as-errors"])
      assert line =~ "debt: Shop.Pricing.compute/2 is tagged as debt (pricing v1, due 2999-06-30)"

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

      baseline(dir, [{@tag_row, 0}])

      assert {0, [line], _} = compile(dir)
      assert line =~ "debt: Shop.Orders.total/1 now calls"
      assert line =~ "This raises its ceiling 0 -> 1."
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

  describe "an overdue tag" do
    test "is printed for the files just compiled, and never fails the compile", %{
      tmp_dir: dir
    } do
      overdue = String.replace(strict(@pricing), "2999-06-30]", "2020-01-31], on_due: :fail")

      shop(dir, %{
        ".debt_ceiling.exs" => "[strict: true, deadlines: [on_due: :fail]]",
        "lib/pricing.ex" => overdue,
        "lib/orders.ex" => with_new_call(),
        "lib/cart.ex" => String.replace(@orders, "Orders", "Cart")
      })

      baseline(dir, [
        {@tag_row, 0},
        {@total_row, 1},
        {["lib/orders.ex", "Shop.Orders.tax/1", "Shop.Pricing.compute/2"], 1},
        {["lib/cart.ex", "Shop.Cart.total/1", "Shop.Pricing.compute/2"], 1}
      ])

      # A test may run over midnight, UTC.
      days = fn -> Date.diff(Date.utc_today(), ~D[2020-01-31]) end
      first = days.()

      assert {0, [cart, orders, "debt: 3 known call sites" <> _], _} =
               compile(dir, ["--warnings-as-errors"])

      for {line, calls} <- [
            {cart, "Shop.Cart.total/1 calls Shop.Pricing.compute/2"},
            {orders, "2 calls of Shop.Pricing.compute/2 in lib/orders.ex"}
          ] do
        assert line in for(
                 n <- first..days.(),
                 do:
                   "debt: #{calls}, overdue since 2020-01-31 (#{n} days): pricing v1. Use Shop.Pricing.quote/2."
               )
      end

      assert {0, [], _} = compile(dir)

      # The other files' calls are in the report only.
      write(dir, %{"lib/cart.ex" => "# Edited.\n" <> String.replace(@orders, "Orders", "Cart")})
      assert {0, [again, "debt: 1 known call site" <> _], _} = compile(dir)
      assert hd(String.split(again, " (")) == hd(String.split(cart, " ("))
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
      baseline(dir, [{@tag_row, 0}, {one, 1}])

      assert {0, [line], _} = compile(dir)
      assert line =~ "debt: Shop.Orders.two/1 now calls Shop.Pricing.compute/2 (v1)."
      assert line =~ "This raises its ceiling 1 -> 2."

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
      baseline(dir, [{@tag_row, 0}, {@support_row, 1}])

      # From nothing, and again.
      for _run <- 1..2 do
        assert {1, [raised, _failed], _} = compile(dir, @strict_args)

        assert raised =~
                 "This raises its ceiling 1 -> 2. 1 of its calls is counted from the baseline, as its " <>
                   "file is not compiled in this environment."
      end

      # The test environment has the call itself.
      for _run <- 1..2 do
        assert {1, [raised, _failed | _], _} = compile(dir, @strict_args, "test")
        assert raised =~ ~r/This raises its ceiling 1 -> 2\.\z/
      end
    end

    test "do not keep a moved call undecided when they hold no debt", %{tmp_dir: dir} do
      with_support(dir, %{"test/support/case.ex" => "defmodule Shop.Case do\nend\n"})

      baseline(dir, [
        {@tag_row, 0},
        {["lib/gone.ex", "Shop.Gone.total/1", "Shop.Pricing.compute/2"], 1}
      ])

      for env <- [nil, nil, "test", "test"] do
        assert {0, [holds], _} = compile(dir, @strict_args, env)
        assert holds =~ ~r/Its ceiling of 1 holds; run mix debt_ceiling to update \S+\z/
      end
    end

    test "with a known call, a moved one holds and the message says what it rests on", %{
      tmp_dir: dir
    } do
      with_support(dir, %{})
      gone = ["lib/gone.ex", "Shop.Gone.total/1", "Shop.Pricing.compute/2"]
      baseline(dir, [{@tag_row, 0}, {@support_row, 1}, {gone, 1}])

      for _run <- 1..2 do
        assert {0, [holds], _} = compile(dir, @strict_args)
        assert holds =~ "Its ceiling of 2 holds; "
        assert holds =~ "1 of its calls is counted from the baseline"
      end
    end
  end
end
