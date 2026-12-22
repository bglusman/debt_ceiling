defmodule DebtCeiling.ReleaseTest do
  use ExUnit.Case, async: true

  # The repository's Ruby history already has tags v0.1.1 and v0.2.0, so Elixir releases are tagged
  # elixir-v<version> and HexDocs links to those tags.
  test "HexDocs source links point at the elixir-v release tag" do
    config = Mix.Project.config()
    assert config[:docs][:source_ref] == "elixir-v" <> config[:version]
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
