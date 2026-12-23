defmodule DebtCeiling.Sources.OptionChecksTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Sources.OptionChecks

  test "check_string/2 accepts an absent key or a non-empty string" do
    assert OptionChecks.check_string([], :message) == :ok
    assert OptionChecks.check_string([message: "m"], :message) == :ok

    for bad <- ["", :m, nil] do
      assert {:error, "message must be a non-empty string, got: " <> _} =
               OptionChecks.check_string([message: bad], :message)
    end
  end

  test "check_allowed_in/1 accepts an absent key or a list of valid globs" do
    assert OptionChecks.check_allowed_in([]) == :ok
    assert OptionChecks.check_allowed_in(allowed_in: ["lib/a.ex", "test/**"]) == :ok

    assert {:error, "allowed_in must be a list of strings, got: \"lib\""} =
             OptionChecks.check_allowed_in(allowed_in: "lib")

    assert {:error, "allowed_in: invalid glob \"lib/{a\"" <> _} =
             OptionChecks.check_allowed_in(allowed_in: ["lib/{a"])
  end

  test "describe_allowed_in/1 lists the globs or says there are none" do
    assert OptionChecks.describe_allowed_in([]) == "(no files)"
    assert OptionChecks.describe_allowed_in(allowed_in: ["a", "b/**"]) == "a, b/**"
  end
end
