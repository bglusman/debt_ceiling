defmodule DebtCeiling.Install.VersionsTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Install.Versions

  defp found(path, text) do
    case Versions.find([{path, text}]) do
      %{comment: "From " <> _} = found -> {found.elixir, found.otp}
      _ -> nil
    end
  end

  test "a version file's minor Elixir version and major OTP version" do
    for {path, text} <- [
          {".tool-versions", "elixir 1.18.2-otp-27\nerlang 27.2.1\n"},
          {".tool-versions", "nodejs 22.1.0\nerlang   27.3.4.2 # LTS\nelixir 1.18\n"},
          {".tool-versions", "elixir 1.18.2-otp-27\n"},
          {"mise.toml", ~s([tools]\nerlang = "27"\n"elixir" = '1.18.2-otp-27'\n)}
        ] do
      assert found(path, text) == {"1.18", "27"}, text
    end
  end

  test "a version file that does not name a released version of both" do
    for text <- [
          "",
          "elixir 1.18.2\n",
          "erlang 27.2\n",
          "elixir latest\nerlang latest\n",
          "elixir 1\nerlang 27\n",
          "elixir ref:main\nerlang 27.2\n",
          "elixir 1.20.0-rc.1-otp-28\nerlang 28.0\n",
          "elixir 1.19.0\nerlang 28.0-rc1\n",
          "# elixir 1.18.2\n# erlang 27.2\n"
        ] do
      assert found(".tool-versions", text) == nil, text
    end
  end

  test "a workflow's versions, as they are written" do
    for {elixir, otp, expected} <- [
          {~s("1.18.x"), "27", {"1.18.x", "27"}},
          {"'~> 1.18'", ~s("27.2" # the LTS), {"~> 1.18", "27.2"}},
          {"1.18.2\r", "27\r", {"1.18.2", "27"}}
        ] do
      text = "      with:\n        elixir-version: #{elixir}\n        otp-version: #{otp}\n"
      assert found("ci.yml", text) == expected, text
    end
  end

  test "a workflow whose versions are computed, or not one of each" do
    for {elixir, otp} <- [
          {"${{ matrix.elixir }}", "27"},
          {"1.18", "${{ env.OTP }}"},
          {"1.18\n        elixir-version: 1.19", "27"},
          {"", "27"},
          {"1.18", "27\n        otp-version: ${{ matrix.otp }}"}
        ] do
      text = "        elixir-version: #{elixir}\n        otp-version: #{otp}\n"
      assert found("ci.yml", text) == nil, text
    end

    assert found("ci.yml", "        version-file: .tool-versions\n") == nil
  end

  test "the first file that names them, else the versions of this VM" do
    files = [
      {".tool-versions", "nodejs 22.1.0\n"},
      {"mise.toml", ~s(elixir = "1.17"\nerlang = "26"\n)},
      {"ci.yml", "elixir-version: 1.18\notp-version: 27\n"}
    ]

    assert Versions.find(files) == %{elixir: "1.17", otp: "26", comment: "From mise.toml."}

    assert %{elixir: elixir, otp: otp, comment: "The versions the installer ran on" <> _} =
             Versions.find([])

    assert String.starts_with?(System.version(), elixir)
    assert otp == System.otp_release()
  end
end
