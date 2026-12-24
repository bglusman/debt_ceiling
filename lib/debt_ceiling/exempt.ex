defmodule DebtCeiling.Exempt do
  @moduledoc false
  # The one meaning of a rule's `exempt_marker:`, for every source: a marker in a comment after code on a
  # line exempts that line; in a comment alone on its line, that line and the next one.
  #
  # The marker is a text, which the comment's text contains, or a regex, which it matches. The comment's
  # text runs from the comment's own start (for Elixir, its `#`) to the end of the line, so a regex can
  # require a reason: `~r/^#\s*trust:\s*\S/`.
  #
  # Where the comments are:
  #
  #   * `.ex` and `.exs` files are parsed, and the comments are the parser's: a `#` in a string or a
  #     heredoc is not one. A file that does not parse is read as text with `#` for the comment start.
  #   * Any other file is read as text, without parsing it, for the comment starts its extension says
  #     (`//` and `/*` for C-like languages, `--` for SQL, `<!--` for HTML and so on; a file of no kind
  #     known takes `#`, `//`, `--`, `/*` and `<!--`). A start inside a string is taken for a comment
  #     (`"a // b"`), and a block comment's lines are comments only where the line starts with `*` or `/*`:
  #     what is exempted is a line that a marker is seen on in a comment, never a line that is not near one.

  alias DebtCeiling.Finding

  @type marker :: String.t() | Regex.t()

  @hash ~w(.rb .py .sh .bash .zsh .yml .yaml .toml .conf .cfg .tf .mk .pl .r .ps1 .gitignore .dockerignore .env)
  @c_like ~w(.js .jsx .ts .tsx .mjs .cjs .java .c .h .cc .cpp .hpp .cs .go .rs .swift .kt .scala .php .scss .less .dart .proto)
  @markup ~w(.html .htm .xml .svg .md .markdown .vue)
  @template ~w(.eex .heex .leex)
  @sql ~w(.sql .lua .hs .elm)
  @percent ~w(.erl .hrl .tex)
  @unknown ["#", "//", "--", "/*", "<!--"]
  @hash_names ~w(Dockerfile Makefile Gemfile Rakefile Procfile)

  @doc false
  # `:ok` when `exempt_marker:` is absent, a non-empty string, or a regex that does not match an empty text
  # (it would exempt every comment).
  @spec validate(keyword()) :: :ok | {:error, String.t()}
  def validate(opts) do
    case Keyword.fetch(opts, :exempt_marker) do
      :error ->
        :ok

      {:ok, marker} when is_binary(marker) and marker != "" ->
        :ok

      {:ok, %Regex{} = marker} ->
        if Regex.match?(marker, ""),
          do:
            {:error,
             "exempt_marker #{inspect(marker)} matches an empty text, so it would exempt every comment"},
          else: :ok

      {:ok, other} ->
        {:error, "exempt_marker must be a non-empty string or a regex, got: #{inspect(other)}"}
    end
  end

  @doc false
  # For `explain/1`.
  @spec describe(marker() | nil) :: String.t()
  def describe(nil), do: "nothing (no exempt_marker)"

  def describe(marker) do
    what =
      if is_struct(marker, Regex),
        do: "matches #{inspect(marker)}",
        else: "contains #{inspect(marker)}"

    "a line with a comment after code that #{what}, and a line with such a comment alone on it " <>
      "and the line after."
  end

  @doc false
  # The lines of `text`, the content of `file`, that the marker exempts.
  @spec lines(String.t(), String.t(), marker()) :: MapSet.t(pos_integer())
  def lines(text, file, marker) do
    if Path.extname(file) in [".ex", ".exs"] do
      case Code.string_to_quoted_with_comments(text, file: file, emit_warnings: false) do
        {:ok, _ast, comments} -> comment_lines(comments, marker)
        {:error, _reason} -> text_lines(text, ["#"], marker)
      end
    else
      text_lines(text, starters(file), marker)
    end
  end

  @doc false
  # The lines exempted by the comments of an Elixir file, as `Code.string_to_quoted_with_comments/2` gives
  # them: a comment with code before it on its line (`previous_eol_count` 0) exempts its line.
  @spec comment_lines([map()], marker() | nil) :: MapSet.t(pos_integer())
  def comment_lines(_comments, nil), do: MapSet.new()

  def comment_lines(comments, marker) do
    for %{line: line, text: text} = comment <- comments,
        matches?(marker, text),
        exempt <- if(comment.previous_eol_count == 0, do: [line], else: [line, line + 1]),
        into: MapSet.new(),
        do: exempt
  end

  @doc false
  # The findings that are not on an exempt line. Reads each file with a finding that has a line; a finding
  # with no line is never exempt, nor is one in a file that cannot be read: not exempting counts more,
  # never less.
  @spec drop([Finding.t()], String.t(), marker() | nil) :: [Finding.t()]
  def drop(findings, _root, nil), do: findings

  def drop(findings, root, marker) do
    exempt =
      findings
      |> Enum.filter(&is_integer(&1.line))
      |> Enum.map(& &1.file)
      |> Enum.uniq()
      |> Map.new(&{&1, file_lines(root, &1, marker)})

    Enum.reject(findings, fn %Finding{file: file, line: line} ->
      is_integer(line) and MapSet.member?(Map.get(exempt, file, MapSet.new()), line)
    end)
  end

  defp file_lines(root, file, marker) do
    case File.read(Path.join(root, file)) do
      {:ok, text} -> lines(text, file, marker)
      {:error, _reason} -> MapSet.new()
    end
  end

  # Text.

  defp text_lines(text, starters, marker) do
    text
    |> :binary.split("\n", [:global])
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, number} -> line_exempts(line, number, starters, marker) end)
    |> MapSet.new()
  end

  # The line, and the next if the comment is alone, for the first comment start that has the marker after it.
  defp line_exempts(line, number, starters, marker) do
    starts =
      for starter <- starters,
          {at, _length} <- :binary.matches(line, starter),
          before = binary_part(line, 0, at),
          # A block comment's `*` starts a comment only as the first thing on a line.
          starter != "*" or blank?(before),
          do: {at, before}

    Enum.find_value(Enum.sort(starts), [], fn {at, before} ->
      comment = binary_part(line, at, byte_size(line) - at)

      if matches?(marker, comment),
        do: if(blank?(before), do: [number, number + 1], else: [number])
    end)
  end

  defp blank?(text), do: String.trim(text) == ""

  defp matches?(marker, text) when is_binary(marker), do: String.contains?(text, marker)

  # A unicode regex cannot read text that is not valid UTF-8: it matches nothing there.
  defp matches?(%Regex{} = marker, text) do
    Regex.match?(marker, text)
  rescue
    ArgumentError -> false
  end

  defp starters(file) do
    ext = file |> Path.extname() |> String.downcase()
    base = Path.basename(file)

    cond do
      ext in @hash or base in @hash_names -> ["#"]
      ext in @c_like -> ["//", "/*", "*"]
      ext == ".css" -> ["/*", "*"]
      ext in @markup -> ["<!--"]
      ext in @template -> ["<!--", "<%!--"]
      ext in @sql -> ["--", "/*", "*"]
      ext in @percent -> ["%"]
      ext == ".ini" -> [";", "#"]
      ext == "" and String.starts_with?(base, ".") -> ["#"]
      true -> @unknown
    end
  end
end
