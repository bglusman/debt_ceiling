defmodule DebtCeiling.WordsTest do
  use ExUnit.Case, async: true
  doctest DebtCeiling.Words

  alias DebtCeiling.Words

  describe "escape_line/1" do
    test "escapes a leading :: and ##[ anywhere, visibly" do
      assert Words.escape_line("::error::x") == "\\::error::x"
      assert Words.escape_line("  ::error::x") == "  \\::error::x"
      assert Words.escape_line("\u00a0\u3000::error::x") == "\u00a0\u3000\\::error::x"
      assert Words.escape_line("a ##[error]b") == "a #\\#[error]b"
      assert Words.escape_line("###[x") == "##\\#[x"
      # Elsewhere in a line `::` is only text.
      assert Words.escape_line("lib/a.ex: ::") == "lib/a.ex: ::"
    end

    test "escapes C1 controls, line and paragraph separators and bidi controls" do
      assert Words.escape_line("a\u0085b") == "a\\x85b"
      assert Words.escape_line("a\u2028\u2029b") == "a\\u{2028}\\u{2029}b"

      for cp <- [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069] do
        assert Words.escape_line(<<cp::utf8>>) == "\\u{#{Integer.to_string(cp, 16)}}"
      end
    end

    test "leaves ordinary text, accents and emoji alone" do
      assert Words.escape_line("lib/caf\u00e9 \u{1F600}.ex") == "lib/caf\u00e9 \u{1F600}.ex"
    end

    test "escapes every byte it cannot read as text when the text is not valid UTF-8" do
      assert Words.escape_line(<<"a", 0xC2, 0x85, 0xFF, "\n">>) == "a\\xC2\\x85\\xFF\\n"
    end
  end

  test "escape_lines/1 escapes each line and keeps the line breaks" do
    assert Words.escape_lines("a\n::b\e\n  ##[c]") == "a\n\\::b\\x1B\n  #\\#[c]"
  end
end
