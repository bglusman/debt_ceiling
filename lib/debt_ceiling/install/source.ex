defmodule DebtCeiling.Install.Source do
  @moduledoc false
  # Elixir source as text and AST together, to read a list literal and splice an entry into it.
  #
  # Literals are wrapped in `:__block__` nodes, which gives every one a position. Positions are byte
  # offsets into the text; `bare` is the text with its comments blanked out, so that a comma or a bracket
  # in a comment is not taken for one of the list's.

  @enforce_keys [:text, :bare, :ast, :lines]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          text: String.t(),
          bare: String.t(),
          ast: Macro.t(),
          lines: %{pos_integer() => {non_neg_integer(), String.t()}}
        }

  @doc false
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse(text) do
    options = [
      columns: true,
      token_metadata: true,
      emit_warnings: false,
      unescape: false,
      literal_encoder: fn literal, meta -> {:ok, {:__block__, meta, [literal]}} end
    ]

    case Code.string_to_quoted_with_comments(text, options) do
      {:ok, ast, comments} ->
        lines = lines(text)
        {:ok, %__MODULE__{text: text, bare: blank(text, comments, lines), ast: ast, lines: lines}}

      {:error, _} ->
        :error
    end
  end

  # Each line's offset and text, by its number.
  defp lines(text) do
    {lines, _offset} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(0, &{{&2, &1}, &2 + byte_size(&1) + 1})

    lines |> Enum.with_index(1) |> Map.new(fn {line, number} -> {number, line} end)
  end

  defp blank(text, comments, lines) do
    Enum.reduce(comments, text, fn comment, text ->
      size = byte_size(comment.text)
      splice(text, offset(lines, comment), size, String.duplicate(" ", size))
    end)
  end

  # A column counts code points.
  defp offset(lines, position) do
    {start, line} = Map.fetch!(lines, position[:line])

    before =
      line |> String.codepoints() |> Enum.take(position[:column] - 1) |> IO.iodata_length()

    start + before
  end

  defp splice(text, offset, size, new) do
    rest = offset + size
    binary_part(text, 0, offset) <> new <> binary_part(text, rest, byte_size(text) - rest)
  end

  # Where the text before `offset` ends, without the space after it.
  defp trimmed(text, offset),
    do: text |> binary_part(0, offset) |> String.trim_trailing() |> byte_size()

  @doc false
  # The items of a list literal; nil for anything else.
  @spec items(Macro.t()) :: [Macro.t()] | nil
  def items({:__block__, meta, [list]}) when is_list(list), do: if(meta[:closing], do: list)
  def items(_node), do: nil

  @doc false
  # The value of a key of a keyword list literal: `:none` when it has no such key, `:unknown` when that
  # cannot be told (an item is not written as `key: value`) or the key is there twice.
  @spec fetch(Macro.t(), atom()) :: {:ok, Macro.t()} | :none | :unknown
  def fetch(list, key) do
    items = items(list)

    if Enum.all?(items, &match?({{:__block__, _, [_]}, _}, &1)) do
      case for {{:__block__, _, [^key]}, value} <- items, do: value do
        [] -> :none
        [value] -> {:ok, value}
        _ -> :unknown
      end
    else
      :unknown
    end
  end

  @doc false
  # The text of a list or tuple literal.
  @spec slice(t(), Macro.t()) :: String.t()
  def slice(source, {_, meta, _}) do
    from = offset(source.lines, meta)
    binary_part(source.text, from, offset(source.lines, meta[:closing]) + 1 - from)
  end

  @doc false
  # The text with `entry` added at the end of a list literal, on a line of its own, after the list's
  # comments.
  @spec append(t(), Macro.t(), String.t()) :: String.t()
  def append(source, {:__block__, meta, [_]}, entry) do
    closing = offset(source.lines, meta[:closing])
    # Where the last item ends, and where the comments after it do.
    last = trimmed(source.bare, closing)
    comments = trimmed(source.text, closing)
    comma = if binary_part(source.bare, last - 1, 1) in ["[", ","], do: "", else: ","

    source.text
    |> splice(comments, 0, "\n" <> entry)
    |> splice(last, 0, comma)
  end

  @doc false
  # The text with the value of a key of a keyword list literal made `value ++ list`; `:error` when the
  # key is not written plainly.
  @spec concat(t(), Macro.t(), atom(), String.t()) :: {:ok, String.t()} | :error
  def concat(source, keyword, key, list) do
    [{{_, meta, _}, value} | rest] =
      Enum.drop_while(items(keyword), &(not match?({{:__block__, _, [^key]}, _}, &1)))

    start = offset(source.lines, meta)
    name = "#{key}:"

    if binary_part(source.text, start, byte_size(name)) == name do
      from = start + byte_size(name)
      size = value_end(source, keyword, rest) - from
      old = source.text |> binary_part(from, size) |> String.trim_leading()
      new = if operand?(value), do: old, else: "(" <> old <> ")"
      {:ok, splice(source.text, from, size, " " <> new <> " ++ " <> list)}
    else
      :error
    end
  end

  # A value ends before the comma of the next item, or the closing bracket (after a last comma).
  defp value_end(source, {_, meta, _}, rest) do
    next =
      case rest do
        [{{_, meta, _}, _} | _] -> offset(source.lines, meta)
        [] -> offset(source.lines, meta[:closing])
      end

    value = source.bare |> binary_part(0, next) |> String.trim_trailing()
    value |> String.trim_trailing(",") |> String.trim_trailing() |> byte_size()
  end

  # What needs no parentheses before `++`: a list, another `++` (they group from the right), a variable or an
  # attribute, and a call that ends in one.
  defp operand?({:__block__, _, [list]}) when is_list(list), do: true
  defp operand?({:++, _, [_, right]}), do: operand?(right)
  defp operand?({:@, _, [{_, _, nil}]}), do: true
  defp operand?({name, _, nil}) when is_atom(name), do: true

  defp operand?({name, meta, args}) when is_list(args),
    do: (is_tuple(name) or Macro.operator?(name, length(args)) == false) and meta[:closing] != nil

  defp operand?(_node), do: false
end
