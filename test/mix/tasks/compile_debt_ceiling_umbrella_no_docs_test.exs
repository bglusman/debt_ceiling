defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaNoDocsTest do
  # Apps compiled without docs, whose tags cannot be read.
  use DebtCeiling.Test.UmbrellaCase, async: true

  # The debt rule's source, defined by the config itself when the package has none of that name.
  @rule """
  unless Code.ensure_loaded?(DebtCeiling.Sources.DebtTags) do
    defmodule DebtCeiling.Sources.DebtTags do
      def findings(_ctx, _opts), do: {:ok, []}
    end
  end

  [rules: [debt_calls: [source: DebtCeiling.Sources.DebtTags, policy: :ceiling]]]
  """

  # Vault is compiled after the app that calls it, attic, which does not declare it.
  defp undeclared(vault) do
    %{
      ".debt_ceiling.exs" => @rule,
      "apps/attic/mix.exs" => mix_exs(:attic, @shared),
      "apps/attic/lib/attic.ex" => String.replace(@attic, "Old.go", "Vault.go"),
      "apps/vault/mix.exs" => vault,
      "apps/vault/lib/vault.ex" => "defmodule Vault do\n  def go, do: :ok\nend\n"
    }
  end

  @missing "debt: docs are missing for Vault in vault; debt tags cannot be read. " <>
             "Compile vault with docs: remove docs: false from its elixirc_options " <>
             "if it is there, then run mix compile --force"

  test "missing docs of an app that is not declared are told once", %{tmp_dir: dir} do
    umbrella(dir, undeclared(mix_exs(:vault, @last, ", docs: false")))
    baseline(dir, [{@tag_row, 0}, {@front_row, 1}])

    # Nothing of vault is there yet when attic is checked, so vault says it.
    disabled =
      "debt: docs are disabled for vault; debt tags cannot be read. Turn docs on in its " <>
        "elixirc_options for this environment, or comment out the :debt_tags rule in .debt_ceiling.exs"

    assert {0, [^disabled, "debt: 1 known call site" <> _], _} = compile(dir)
    assert {0, [@missing], _} = compile(dir)

    # Fixed, which attic sees one compile later.
    write(dir, undeclared(mix_exs(:vault, @last)))
    assert {0, [@missing], _} = compile(dir)
    assert {0, [], _} = compile(dir)
  end

  test "missing docs of an app that is not declared are told in a compile of the calling app only",
       %{tmp_dir: dir} do
    umbrella(dir, undeclared(mix_exs(:vault, @last, ", docs: false")))
    assert {0, _, _} = compile(dir)

    attic = Path.join(dir, "apps/attic")
    assert {0, [@missing], _} = compile(attic, ["--warnings-as-errors"])
  end

  test "missing docs of an app that is not declared are told when it no longer has the compiler",
       %{
         tmp_dir: dir
       } do
    vault = mix_exs(:vault, @last, ", docs: false")
    umbrella(dir, undeclared(vault))
    assert {0, _, _} = compile(dir)

    write(dir, undeclared(String.replace(vault, " ++ [:debt_ceiling]", "")))

    for from <- [dir, dir, Path.join(dir, "apps/attic")] do
      # Which of attic and front Mix compiles first depends on the Elixir version.
      assert {0, lines, _} = compile(from, ["--warnings-as-errors"])
      assert Enum.count(lines, &(&1 == @missing)) == 1
    end
  end

  test "missing docs are told once per app, by the app itself or, without the compiler, its caller",
       %{
         tmp_dir: dir
       } do
    no_docs = mix_exs(:back, @shared, ", docs: false")
    umbrella(dir, %{"apps/back/mix.exs" => no_docs, ".debt_ceiling.exs" => @rule})

    disabled =
      "debt: docs are disabled for back; debt tags cannot be read. Turn docs on in its " <>
        "elixirc_options for this environment, or comment out the :debt_tags rule in .debt_ceiling.exs"

    assert {0, [^disabled], _} = compile(dir)
    assert {0, [^disabled], _} = compile(dir)

    write(dir, %{"apps/back/mix.exs" => String.replace(no_docs, " ++ [:debt_ceiling]", "")})
    assert {0, ["debt: docs are missing for Back.Pricing in back; " <> _], _} = compile(dir)

    # Without a rule that counts debt tags it does not matter.
    write(dir, %{".debt_ceiling.exs" => "[]"})
    assert {0, [], _} = compile(dir)
  end
end
