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
