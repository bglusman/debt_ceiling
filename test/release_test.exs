defmodule DebtCeiling.ReleaseTest do
  # Not async: one test reads the README page that every call of the `:docs` function writes.
  use ExUnit.Case, async: false

  # The repository's Ruby history already has tags v0.1.1 and v0.2.0, so Elixir releases are tagged
  # elixir-v<version> and HexDocs links to those tags.
  test "HexDocs source links point at the elixir-v release tag" do
    config = Mix.Project.config()
    assert config[:docs].()[:source_ref] == "elixir-v" <> config[:version]
  end

  test "HexDocs has the README without its line about the Ruby gem, and no other page has one" do
    pages =
      for extra <- Mix.Project.config()[:docs].()[:extras] do
        path = if is_tuple(extra), do: elem(extra, 0), else: extra
        File.read!(path)
      end

    assert ["# DebtCeiling\n" <> _ = readme | _] = pages
    assert String.ends_with?(File.read!("README.md"), readme)
    refute Enum.any?(pages, &(&1 =~ ~r/ruby gem|tree\/master/i))
  end

  test "igniter, which is optional, is the only dependency of the package" do
    published = for dep <- Mix.Project.config()[:deps], opts = options(dep), !opts[:only], do: dep
    assert [{:igniter, _, [optional: true]}] = published
  end

  test "the package has the installer's templates" do
    assert "priv" in Mix.Project.config()[:package][:files]
  end

  defp options({_name, _requirement, options}), do: options
  defp options({_name, _requirement}), do: []
end
