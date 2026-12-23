defmodule Mix.Tasks.DebtCeiling.DebtTagsTest do
  # `mix debt_ceiling` with a `:debt_tags` rule: what it counts, in which files, and where the rule is set.
  use DebtCeiling.Test.DebtTagsCase, async: true

  alias DebtCeiling.Baseline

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
