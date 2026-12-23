defmodule Mix.Tasks.DebtCeiling.DebtTagsNoDocsTest do
  # Tags that cannot be read, as the project or a dependency that had some is compiled without docs.
  use DebtCeiling.Test.DebtTagsCase, async: true

  alias DebtCeiling.Test.GitRepo

  describe "docs that cannot be read" do
    @disabled "docs are disabled for shop; debt tags cannot be read"

    test "fail the rule, also without the compiler", %{tmp_dir: dir} do
      mix_exs = mix_exs(:shop, "", ", docs: false")
      shop(dir, %{"mix.exs" => mix_exs})
      assert {1, output} = debt(dir)
      assert output =~ @disabled

      write(dir, %{"mix.exs" => String.replace(mix_exs, "[:debt_ceiling]", "[]")})
      assert {1, output} = debt(dir)
      assert output =~ "error: " <> @disabled
    end

    test "leave the baseline as it was, and no tag is taken for gone", %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)
      before = rows(dir)
      assert map_size(before) == 4

      GitRepo.git(dir, ["init", "-q", "-b", "main"])
      GitRepo.git(dir, ["config", "user.name", "Debt Ceiling Test"])
      GitRepo.git(dir, ["config", "user.email", "test@example.com"])
      GitRepo.commit(dir, "base")
      write(dir, %{"mix.exs" => mix_exs(:shop, "", ", docs: false")})

      for args <- [
            ["debt_ceiling"],
            ["debt_ceiling", "--check"],
            ["debt_ceiling", "--check", "--base", "main"],
            ["debt_ceiling.update"]
          ] do
        assert {1, output} = run(dir, args)
        assert output =~ "error: " <> @disabled
        refute output =~ "gone"
        refute output =~ "Updated"
        assert rows(dir) == before
      end
    end

    test "of one module only fail it too", %{tmp_dir: dir} do
      shop(dir)
      assert {0, _} = debt(dir)
      before = rows(dir)
      write(dir, %{"lib/pricing.ex" => @pricing <> "\n"})
      assert {0, _} = run(dir, ["compile", "--no-docs"])

      assert {1, output} = debt(dir)

      assert output =~
               "error: docs are missing for Shop.Pricing in shop; debt tags cannot be read"

      refute output =~ "gone"
      assert rows(dir) == before
    end

    # Many packages have no docs, and no tags: only a tag that the baseline has was surely there.
    test "of a dependency fail the rule when the baseline has a tag of it", %{tmp_dir: dir} do
      dep = fn options ->
        ~s|defmodule Old.MixProject do
             use Mix.Project
             def project, do: [app: :old, version: "0.1.0", elixirc_options: [#{options}]]
           end|
      end

      client = fn tag ->
        "defmodule Old.Client do\n  #{tag}\n  def put(url), do: url\n  def get(url), do: url\nend\n"
      end

      shop(dir, %{
        "mix.exs" => mix_exs(:shop, ~s(, deps: [{:old, path: "vendor/old"}])),
        "vendor/old/mix.exs" => dep.("docs: false"),
        "vendor/old/lib/client.ex" => client.(""),
        "lib/cart.ex" => "defmodule Shop.Cart do\n  def save(x), do: Old.Client.put(x)\nend\n"
      })

      assert {0, _} = debt(dir)
      assert map_size(rows(dir)) == 4

      write(dir, %{
        "vendor/old/mix.exs" => dep.(""),
        "vendor/old/lib/client.ex" => client.("@doc debt: [reason: \"v1\"]")
      })

      assert {0, output} = debt(dir)
      assert output =~ "new Old.Client.put/1: 1"
      before = rows(dir)

      write(dir, %{"vendor/old/mix.exs" => dep.("docs: false")})

      for args <- [["debt_ceiling"], ["debt_ceiling.update"]] do
        assert {1, output} = run(dir, args)
        assert output =~ "error: docs are missing for Old.Client in old; debt tags cannot be read"
        refute output =~ "gone"
        assert rows(dir) == before
      end

      # The config's tag does not need them.
      write(dir, %{
        ".debt_ceiling.exs" => """
        [rules: [debt_calls: [source: :debt_tags]], debt_tags: [{{Old.Client, :put, 1}, reason: "v1"}]]
        """
      })

      assert {0, _} = debt(dir)
    end
  end
end
