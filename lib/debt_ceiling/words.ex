defmodule DebtCeiling.Words do
  @moduledoc false
  # Pieces of the sentences that the compiler, the debt tag source and the terminal report print.

  @named 3
  # How a sentence ends, also inside a quote or parentheses.
  @ends for mark <- [".", "!", "?", "…"], close <- ["", "\"", "'", ")", "”"], do: mark <> close

  @doc """
  At most three of `names` (or `limit`), and how many more there are.

      iex> DebtCeiling.Words.some(["a", "b"])
      "a, b"
      iex> DebtCeiling.Words.some(["a", "b", "c", "d"])
      "a, b, c and 1 more"
  """
  @spec some([String.t()], pos_integer()) :: String.t()
  def some(names, limit \\ @named) do
    case Enum.split(names, limit) do
      {names, []} -> Enum.join(names, ", ")
      {names, rest} -> "#{Enum.join(names, ", ")} and #{length(rest)} more"
    end
  end

  @doc """
  A number, or a list's length, with its noun.

      iex> DebtCeiling.Words.count(1, "day")
      "1 day"
      iex> DebtCeiling.Words.count([:a, :b], "file")
      "2 files"
  """
  @spec count(non_neg_integer() | list(), String.t()) :: String.t()
  def count(list, noun) when is_list(list), do: count(length(list), noun)
  def count(1, noun), do: "1 #{noun}"
  def count(n, noun), do: "#{n} #{noun}s"

  @doc """
  Text that may be a heredoc, with line breaks, on one line.

      iex> DebtCeiling.Words.one_line("old\\n  adapter\\n")
      "old adapter"
  """
  @spec one_line(String.t()) :: String.t()
  def one_line(text), do: text |> String.split() |> Enum.join(" ")

  # What moves or hides text in a terminal or a log: C1 controls, the line and paragraph separators and the
  # bidi embeddings, overrides and isolates.
  @hidden ~r/[\x00-\x1f\x7f\x{80}-\x{9f}\x{2028}\x{2029}\x{202a}-\x{202e}\x{2066}-\x{2069}]/u

  @doc """
  Text on one line, for what a scanned file, git or a failing source can put in a report, safe to print
  as a line that a CI reads:

    * a line break becomes `\\n`, and any other control character (ESC included, and the C1 controls)
      `\\xNN`; a line or paragraph separator and a bidi override or isolate becomes `\\u{NNNN}`;
    * a `::` that starts the text after any spaces (GitHub's runner trims a line's start, white space of any kind,
      before it looks for a command)
      becomes `\\::`, and `##[` (the older command, taken anywhere in a line) becomes `#\\#[`;
    * in text that is not valid UTF-8, every byte that is not printable ASCII becomes `\\xNN`.

      iex> DebtCeiling.Words.escape_line("a\\nb\\e[31m")
      "a\\\\nb\\\\x1B[31m"
      iex> DebtCeiling.Words.escape_line("::error::x ##[error]")
      "\\\\::error::x #\\\\#[error]"
  """
  @spec escape_line(String.t()) :: String.t()
  def escape_line(text) do
    text
    |> hide_controls()
    |> String.replace("##[", "#\\#[")
    |> String.replace(~r/^(\p{Z}*)::/u, "\\1\\\\::")
  end

  # Whole lines: each is escaped on its own, the line breaks between them stay.
  @doc false
  @spec escape_lines(String.t()) :: String.t()
  def escape_lines(text),
    do: text |> String.split("\n") |> Enum.map_join("\n", &escape_line/1)

  defp hide_controls(text) do
    if String.valid?(text) do
      String.replace(text, @hidden, fn <<cp::utf8>> -> escape_code(cp) end)
    else
      # Not text: what cannot be read as printable ASCII is shown as its bytes.
      for <<byte <- text>>,
        into: "",
        do: if(byte in 0x20..0x7E, do: <<byte>>, else: byte_escape(byte))
    end
  end

  defp escape_code(?\n), do: "\\n"
  defp escape_code(cp) when cp < 0x100, do: byte_escape(cp)
  defp escape_code(cp), do: "\\u{" <> Integer.to_string(cp, 16) <> "}"

  defp byte_escape(?\n), do: "\\n"
  defp byte_escape(byte), do: "\\x" <> String.pad_leading(Integer.to_string(byte, 16), 2, "0")

  @doc """
  The lines of text an author wrote in the config (a rule's `message:`), without the blank lines around
  them and the space at the end of each (the indentation stays), each safe to print as a line: `escape_line/1` is applied to
  every line, so only the author's own line breaks are kept.

      iex> DebtCeiling.Words.author_lines("\\nUse Settings.\\n  See the guide.  \\n")
      ["Use Settings.", "  See the guide."]
  """
  @spec author_lines(String.t()) :: [String.t()]
  def author_lines(text) do
    text
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.map(&escape_line/1)
  end

  @doc """
  The sentence that says what to use instead, with a leading space; nothing without it.

      iex> DebtCeiling.Words.use_instead("MyApp.quote/2")
      " Use MyApp.quote/2."
      iex> DebtCeiling.Words.use_instead(nil)
      ""
  """
  @spec use_instead(String.t() | nil) :: String.t()
  def use_instead(nil), do: ""
  def use_instead(instead), do: " Use #{one_line(instead)}."

  @doc """
  A tag's reason as the end of a sentence, or a sentence of its own when it is one.

      iex> DebtCeiling.Words.reason("pricing v1")
      "pricing v1."
      iex> DebtCeiling.Words.reason("Use the new one!")
      "Use the new one!"
      iex> DebtCeiling.Words.reason(nil)
      "no reason given."
  """
  @spec reason(String.t() | nil) :: String.t()
  def reason(nil), do: "no reason given."

  def reason(reason) do
    reason = one_line(reason)
    if String.ends_with?(reason, @ends), do: reason, else: reason <> "."
  end
end
