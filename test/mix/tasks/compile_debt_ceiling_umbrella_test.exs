defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaTest do
  # The compiler in umbrellas: one count for all apps, each call printed by its own app.
  use DebtCeiling.Test.UmbrellaCase, async: true

  test "a tag added to one app finds the calls in another that did not change", %{tmp_dir: dir} do
    umbrella(dir, %{"apps/back/lib/pricing.ex" => @untagged})
    assert {0, [], _} = compile(dir)

    write(dir, %{"apps/back/lib/pricing.ex" => @tagged})
    assert {0, [line], _} = compile(dir)

    assert line =~
             "debt: #{@callee} is tagged as debt (v1) and has no ceiling yet: 1 call site in front"

    # The files and rows are relative to the umbrella's root, from an app's directory too.
    baseline(dir, [{@tag_row, 1}])

    raised =
      "debt: Front.Orders.total/1 now calls #{@callee} (v1).\n  This raises its ceiling 1 -> 2."

    assert {0, [^raised], _} = compile(dir)
    assert {0, [^raised], _} = compile(Path.join(dir, "apps/front"))

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, [], _} = compile(dir)
  end

  test "a call of an overdue tag is printed once, by the app it is in", %{tmp_dir: dir} do
    umbrella(dir, %{
      "apps/back/lib/pricing.ex" =>
        String.replace(@tagged, "\"v1\"", "\"v1\", until: ~D[2020-01-31]"),
      "apps/back/lib/report.ex" => """
      defmodule Back.Report do
        def sum(x), do: Back.Pricing.compute(x, 2)
      end
      """
    })

    overdue = fn lines ->
      for line <- lines, line =~ "overdue", do: hd(String.split(line, ","))
    end

    back = "debt: Back.Report.sum/1 calls #{@callee}"
    front = "debt: Front.Orders.total/1 calls #{@callee}"

    # Without a ceiling, and with a new call that the last app decides.
    assert {0, lines, _} = compile(dir)
    assert overdue.(lines) == [back, front]

    baseline(dir, [{@tag_row, 1}])
    assert {0, lines, _} = compile(dir, ["--force"])
    assert overdue.(lines) == [back, front]
    assert {0, lines, _} = compile(dir)
    assert overdue.(lines) == []
  end

  test "the ceiling is the whole umbrella's, also before the other apps are compiled", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/report.ex" => """
      defmodule Back.Report do
        def sum(x), do: Back.Pricing.compute(x, 2)
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])

    new = "debt: Back.Report.sum/1 now calls #{@callee} (v1).\n  "

    undecided =
      new <>
        "Whether this raises its ceiling of 2 is not decided until apps/front/lib/orders.ex compiles." <>
        @remedy

    raised = new <> "This raises its ceiling 2 -> 3."

    assert {0, [^undecided, ^raised, "debt: 1 known call site" <> _], _} = compile(dir)
    assert {0, [^raised], _} = compile(dir)
  end

  test "a new strict call fails also when a file of another app rescued a module of its own", %{
    tmp_dir: dir
  } do
    umbrella(dir, %{
      "apps/back/lib/pricing.ex" => String.replace(@tagged, "[reason", "[strict: true, reason"),
      "apps/back/lib/optional.ex" => """
      try do
        defmodule Back.Optional do
          def price(x), do: Back.Pricing.compute(x, 2)
          raise "not here"
        end
      rescue
        RuntimeError -> :ok
      end
      """
    })

    baseline(dir, [
      {@tag_row, 1},
      {["apps/back/lib/optional.ex", "Back.Optional.price/1", @callee], 1}
    ])

    raised =
      "debt: Front.Orders.total/1 now calls #{@callee} (v1).\n  This raises its ceiling 2 -> 3."

    # From nothing, and when only the check runs again.
    for _ <- 1..2 do
      assert {1, lines, _} = compile(dir, ["--warnings-as-errors"])
      assert raised in lines
      refute Enum.any?(lines, &(&1 =~ "not decided"))
    end
  end

  test "missing docs of an app that is not declared fail that app only", %{tmp_dir: dir} do
    files = fn options ->
      %{
        "apps/attic/mix.exs" => mix_exs(:attic, @shared),
        "apps/attic/lib/attic.ex" => String.replace(@attic, "Old.go", "Vault.go"),
        "apps/vault/mix.exs" => mix_exs(:vault, @last, options),
        "apps/vault/lib/vault.ex" => "defmodule Vault do\n  def go, do: :ok\nend\n"
      }
    end

    umbrella(dir, files.(", docs: false"))
    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {1, _, _} = compile(dir)
    disabled = "debt: docs are disabled for vault; debt tags cannot be read"
    assert {1, ["debt: docs are missing for Vault in vault; " <> _, ^disabled], _} = compile(dir)

    # Fixed: the earlier app does not stop the compile that brings the docs.
    write(dir, files.(""))
    assert {0, ["debt: docs are missing for Vault in vault; " <> _], _} = compile(dir)
    assert {0, [], _} = compile(dir)
  end

  test "a call into an app that the calling app does not declare is found", %{tmp_dir: dir} do
    umbrella(dir, %{"apps/front/mix.exs" => mix_exs(:front, @shared)})
    # The undeclared app may be compiled later, so the first compile may not see its tags.
    assert {0, _, _} = compile(dir)

    assert {0, [line], _} = compile(dir)

    assert line =~
             "debt: #{@callee} is tagged as debt (v1) and has no ceiling yet: 1 call site in front"
  end

  test "the config is evaluated in the umbrella's root, as mix debt_ceiling does", %{tmp_dir: dir} do
    umbrella(dir, %{
      ".debt_ceiling.exs" => ~S|[debt_tags: [{Back.Pricing, reason: File.read!("reason.txt")}]]|,
      "reason.txt" => "from a file"
    })

    assert {0, lines, _} = compile(dir)
    assert Enum.any?(lines, &(&1 =~ "debt: Back.Pricing is tagged as debt (from a file)"))
  end

  test "a config naming a source of an app not compiled yet is not a problem", %{tmp_dir: dir} do
    umbrella(dir, %{
      ".debt_ceiling.exs" => "[rules: [own: [source: Front.Source, policy: :signal]]]",
      "apps/front/lib/source.ex" => """
      defmodule Front.Source do
        def findings(_ctx, _opts), do: {:ok, []}
      end
      """
    })

    baseline(dir, [{@tag_row, 1}, {@front_row, 1}])
    assert {0, ["debt: 1 known call site" <> _], _} = compile(dir)
  end

  test "an app without docs fails, also when only an app that calls it has the compiler", %{
    tmp_dir: dir
  } do
    no_docs = mix_exs(:back, @shared, ", docs: false")
    umbrella(dir, %{"apps/back/mix.exs" => no_docs})
    assert {1, ["debt: docs are disabled for back; debt tags cannot be read"], _} = compile(dir)

    write(dir, %{"apps/back/mix.exs" => String.replace(no_docs, " ++ [:debt_ceiling]", "")})
    assert {1, ["debt: docs are missing for Back.Pricing in back; " <> _], _} = compile(dir)
  end
end
