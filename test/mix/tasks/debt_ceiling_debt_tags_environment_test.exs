defmodule Mix.Tasks.DebtCeiling.DebtTagsEnvironmentTest do
  # The environment decides what is compiled, and so what a `:debt_tags` rule counts.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  setup {DebtCeiling.Test.TmpDir, :unique}

  @config "[rules: [debt_calls: [source: :debt_tags]]]"

  # Phoenix's router has such routes for :dev.
  @shop """
  defmodule Shop do
    if Mix.env() == :dev do
      def preview(x), do: Shop.Pricing.round(x)

      @doc debt: [reason: "dev only"]
      def reset(x), do: x
    end

    def total(x), do: Shop.Pricing.round(x)
  end
  """

  @pricing """
  defmodule Shop.Pricing do
    @doc debt: [reason: "rounds twice"]
    def round(a), do: a
  end
  """

  defp shop(dir, files \\ %{}) do
    write(
      dir,
      Map.merge(
        %{
          "mix.exs" => mix_exs(:shop),
          ".debt_ceiling.exs" => @config,
          "lib/shop.ex" => @shop,
          "lib/pricing.ex" => @pricing
        },
        files
      )
    )
  end

  defp line(env),
    do:
      "Counted in MIX_ENV=#{env}. If your own run counts differently, use MIX_ENV=#{env} mix " <>
        "debt_ceiling.\n"

  test "a check in another one than the baseline's names it", %{tmp_dir: dir} do
    shop(dir)
    assert {output, 0} = mix(dir, ["debt_ceiling"])
    refute output =~ "Counted in"
    assert {output, 0} = mix(dir, ["debt_ceiling", "--check"])
    refute output =~ "Counted in"

    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"], "test")
    assert output =~ "uncommitted fall in Shop.Pricing.round/1"
    assert output =~ line("test")

    # The tag is still there. The local run passes, and lowers the baseline.
    assert {output, 0} = mix(dir, ["debt_ceiling"], "test")

    assert output =~
             "gone Shop.reset/1 (baseline 1): its tag was removed or renamed, or is not compiled in " <>
               "this environment (or is a dependency's, no longer called)"

    assert output =~ line("test")

    # Without MIX_ENV a rise is most likely just that.
    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"])
    assert output =~ "rose Shop.Pricing.round/1"
    refute output =~ "MIX_ENV"

    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"], "dev")
    assert output =~ line("dev")
  end

  test "a tag that is gone names it also without MIX_ENV", %{tmp_dir: dir} do
    shop(dir)
    assert {_output, 0} = mix(dir, ["debt_ceiling"])
    write(dir, %{"lib/pricing.ex" => String.replace(@pricing, ~r/@doc.*/, "")})
    assert {output, 0} = mix(dir, ["debt_ceiling"])
    assert output =~ "gone Shop.Pricing.round/1"
    assert output =~ line("dev")
  end

  test "a rule on source files only gets the command, when MIX_ENV is set", %{tmp_dir: dir} do
    shop(dir, %{
      ".debt_ceiling.exs" => "[rules: [atoms: [pattern: {:call, String, :to_atom}]]]"
    })

    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"], "test")
    assert output =~ "no committed baseline: run mix debt_ceiling"
    assert output =~ "To run this yourself, use MIX_ENV=test mix debt_ceiling.\n"
    refute output =~ "Counted in"

    assert {output, 1} = mix(dir, ["debt_ceiling", "--check"])
    refute output =~ "MIX_ENV"
  end

  test "is not named when nothing was counted", %{tmp_dir: dir} do
    shop(dir, %{"mix.exs" => mix_exs(:shop, "", ", docs: false")})
    assert {output, 1} = mix(dir, ["debt_ceiling"], "test")
    assert output =~ "docs are disabled for shop"
    refute output =~ "Counted in"
  end
end
