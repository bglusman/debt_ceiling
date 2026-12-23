defmodule DebtCeiling.E2EDebtTagsTest do
  # The life of a debt tag in one git repository: each step starts from what the one before left there.
  use ExUnit.Case, async: true

  import DebtCeiling.Test.MixProject

  alias DebtCeiling.Test.GitRepo

  @moduletag :e2e

  setup do
    repo = GitRepo.new()
    on_exit(fn -> GitRepo.cleanup(repo) end)
    %{repo: repo}
  end

  defp pricing(until) do
    """
    defmodule Shop.Pricing do
      @doc debt: [reason: "pricing v1", until: ~D[#{until}]]
      def compute(a, b), do: a * b
    end
    """
  end

  defp orders(names) do
    functions = for name <- names, do: "  def #{name}(x), do: Shop.Pricing.compute(x, 2)\n"
    "defmodule Shop.Orders do\n#{functions}end\n"
  end

  test "seeded, added to on a branch, paid down, and overdue", %{repo: repo} do
    write(repo, %{
      "mix.exs" => mix_exs(:shop),
      ".gitignore" => "/_build\n",
      ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]",
      "lib/pricing.ex" => pricing("2999-06-30"),
      "lib/orders.ex" => orders(~w(total tax))
    })

    assert {output, 0} = mix(repo, ["debt_ceiling"])
    assert output =~ "Updated .debt_ceiling/debt_calls.txt (none -> 2). Commit this change."
    GitRepo.commit(repo, "tag the old pricing")

    # A new call on a branch: the compiler says so at once, and CI refuses it.
    GitRepo.branch(repo, "feature")
    write(repo, %{"lib/orders.ex" => orders(~w(total tax refund))})
    assert {output, 0} = mix(repo, ["compile"])

    assert [new_call] = debt_lines(output) |> Enum.filter(&(&1 =~ "now calls"))
    assert new_call =~ "debt: Shop.Orders.refund/1 now calls Shop.Pricing.compute/2 (pricing v1"
    assert new_call =~ "raises its ceiling 2 -> 3"

    GitRepo.commit(repo, "add a call")
    assert {output, 1} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    assert output =~ "FAIL debt_calls: 3 (baseline 2, base 2)"

    # Two calls removed instead: the fall is written, and CI is content once it is committed.
    write(repo, %{"lib/orders.ex" => orders(~w(refund))})
    assert {output, 0} = mix(repo, ["debt_ceiling"])
    assert output =~ "Updated .debt_ceiling/debt_calls.txt (2 -> 1). Commit this change."
    GitRepo.commit(repo, "pay down")
    assert {output, 0} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    assert output =~ "debt_calls: 1 (baseline 1, base 2)"

    # The deadline passes with a call left.
    write(repo, %{"lib/pricing.ex" => pricing("2020-01-31")})
    assert {output, 0} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    [above, report] = String.split(output, "Overdue debt\n", parts: 2)
    refute above =~ "debt_calls"

    assert report =~
             ~r/\A  Shop\.Pricing\.compute\/2 was due 2020-01-31 \(.* in lib\/orders\.ex\.\n/

    assert report =~ "debt_calls: 1"
  end

  # A base side written by alpha.1 has 1 in a tag's own row, where a file of this version has 0.
  test "a base side of alpha.1 hides no new call, and an upgrade alone is no rise", %{repo: repo} do
    write(repo, %{
      "mix.exs" => mix_exs(:shop),
      ".gitignore" => "/_build\n",
      ".debt_ceiling.exs" => "[rules: [debt_calls: [source: :debt_tags]]]",
      "lib/pricing.ex" => pricing("2999-06-30"),
      "lib/orders.ex" => orders(~w(total tax)),
      ".debt_ceiling/debt_calls.txt" => """
      # rule: debt_calls
      # version: 1
      lib/orders.ex\tShop.Orders.tax/1\tShop.Pricing.compute/2\t1
      lib/orders.ex\tShop.Orders.total/1\tShop.Pricing.compute/2\t1
      lib/pricing.ex\t(tag)\tShop.Pricing.compute/2\t1
      """
    })

    GitRepo.commit(repo, "alpha.1")
    GitRepo.branch(repo, "upgrade")

    # The upgrade alone: the file is to be written again, and that is no rise.
    assert {output, 1} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    assert output =~ "uncommitted fall"
    assert {output, 0} = mix(repo, ["debt_ceiling", "--base", "main"])
    assert output =~ "Updated .debt_ceiling/debt_calls.txt (3 -> 2)."
    GitRepo.commit(repo, "upgrade")
    assert {output, 0} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    assert output =~ "ok debt_calls: 2 (baseline 2, base 2)"

    # One new call after it: a rise against the alpha.1 base, though its total is one higher.
    write(repo, %{"lib/orders.ex" => orders(~w(total tax refund))})
    assert {output, 0} = mix(repo, ["debt_ceiling.update"])
    assert output =~ "(2 -> 3)"
    GitRepo.commit(repo, "add a call")
    assert {output, 1} = mix(repo, ["debt_ceiling", "--check", "--base", "main"])
    assert output =~ "FAIL debt_calls: 3 (baseline 3, base 2)"
    assert output =~ "rose Shop.Pricing.compute/2: 3 (baseline 3, base 2)"
  end
end
