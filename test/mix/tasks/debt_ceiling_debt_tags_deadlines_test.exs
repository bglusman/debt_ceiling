defmodule Mix.Tasks.DebtCeiling.DebtTagsDeadlinesTest do
  # What `mix debt_ceiling` does with the `until:` and `on_due:` of debt tags.
  use DebtCeiling.Test.DebtTagsCase, async: true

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
                 #{@compute} was due 2999-06-30 (12 days ago): pricing v1. 2 call sites in lib/orders.ex. Use Shop.Pricing.quote/2.

               ok debt_calls: 2 (baseline 2)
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
      assert output =~ "FAIL debt_calls: 2\n"

      assert output =~
               "  note: #{@compute} (lib/pricing.ex:3) is overdue (on_due: :fail): remove its " <>
                 "calls or move until:\n"

      refute output =~ "Ask."
      refute output =~ "note: #{@round}"
      assert output =~ " in lib/orders.ex. Fails the run. Use Shop.Pricing.quote/2.\n"
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (none -> 2)"
      assert {1, _} = debt(dir, ["--check"])

      # One of the two calls is paid off.
      one = String.replace(@orders, ~r/  def tax.*\n/, "")
      write(dir, %{"lib/orders.ex" => one})
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "uncommitted fall in #{@compute}"
      assert {1, output} = debt(dir)
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (2 -> 1)"

      # An update records what it counts, and says that the deadline is still missed.
      write(dir, %{"lib/orders.ex" => @orders})
      assert {0, output} = run(dir, ["debt_ceiling.update"])
      assert output =~ "Overdue debt\n"
      assert output =~ "REVIEW debt_calls: 2"
      assert output =~ "note: #{@compute} (lib/pricing.ex:3) is overdue (on_due: :fail)"
      refute output =~ "Fails the run."
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (1 -> 2)"

      write(dir, %{"lib/orders.ex" => "defmodule Shop.Orders do\nend\n"})
      assert {0, output} = debt(dir)
      refute output =~ "Overdue"
      assert output =~ "Updated .debt_ceiling/debt_calls.txt (2 -> 0)"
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
        for %{"data" => data} = finding <- rule["findings"],
            do:
              {finding["kind"], data["overdue"],
               data["deadline"] && Map.take(data["deadline"], ["until", "set_in"])}

      due = %{"until" => "2020-01-31", "set_in" => "tag"}
      calls = List.duplicate({"debt_call", true, nil}, 3)
      # The third tag, `round/1`, has no calls.
      assert Enum.sort(marked) ==
               calls ++ [{"debt_tag", false, nil} | List.duplicate({"debt_tag", true, due}, 2)]

      # What the tag says is in its finding too.
      assert [%{"reason" => "v2", "until" => "2020-01-31", "instead" => nil}] =
               for(
                 %{"kind" => "debt_tag", "data" => %{"reason" => "v2"} = data} <-
                   rule["findings"],
                 do: data
               )
    end

    test "a date that cannot be read is no pass, and fails with on_due: :fail", %{tmp_dir: dir} do
      shop(dir, %{"lib/pricing.ex" => due(~s(until: "2020-01-31"), ~s(, until: "2020-01-31"))})

      note =
        "note: the tag of #{@compute} (lib/pricing.ex:3) has problems: until must be a Date"

      assert {0, output} = debt(dir)
      assert output =~ "REVIEW debt_calls: 2\n"
      assert output =~ note <> "\n"
      # Without a call it can be no missed deadline, but it is wrong all the same.
      assert output =~ "note: the tag of #{@round} (lib/pricing.ex:6) has problems: until must be"
      refute output =~ "Overdue"

      config = "[rules: [debt_calls: [source: :debt_tags]], deadlines: [on_due: :fail]]"
      write(dir, %{".debt_ceiling.exs" => config})
      assert {1, output} = debt(dir, ["--check"])
      assert output =~ "FAIL debt_calls: 2 (baseline 2)\n"

      assert output =~
               note <> "; with on_due: :fail, mix debt_ceiling fails until they are fixed\n"

      # Each of these was meant to be a deadline that fails.
      write(dir, %{".debt_ceiling.exs" => @rule})

      for {tag, status, problems} <- [
            {~s(untill: "2020-01-31", on_due: :fail), 1,
             "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline; on_due needs an until; with on_due: :fail, mix debt_ceiling fails"},
            {"on_due: :fail", 1,
             "on_due needs an until; with on_due: :fail, mix debt_ceiling fails until they are fixed"},
            {"until: ~D[2020-01-31], ondue: :fail", 0,
             "unknown key :ondue (known: reason, instead, until, strict, on_due); it may hide a deadline"}
          ] do
        write(dir, %{"lib/pricing.ex" => due(tag)})
        assert {^status, output} = debt(dir)
        assert output =~ if(status == 1, do: "FAIL debt_calls", else: "REVIEW debt_calls")

        assert output =~
                 "note: the tag of #{@compute} (lib/pricing.ex:3) has problems: #{problems}"
      end

      write(dir, %{"lib/orders.ex" => "defmodule Shop.Orders do\nend\n"})
      assert {0, output} = debt(dir)
      assert output =~ "ok debt_calls: 0"
    end
  end
end
