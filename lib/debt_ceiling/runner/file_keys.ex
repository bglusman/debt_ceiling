defmodule DebtCeiling.Runner.FileKeys do
  @moduledoc false
  # The rule keys `allowed_in:` and `exempt_marker:`, for a source that reads files and does not take
  # them itself (the built-in pattern and regex sources do, each reading `exempt_marker:` its own way).
  # The runner takes the allowed files out of the files it gives the source and drops the findings on
  # exempt lines, so the source does nothing for either, on HEAD and on the base side alike.
  #
  # A finding is exempt when its line holds the marker, or when the line before it does and nothing
  # before the marker on that line is a letter or a digit: a comment on a line of its own, whatever the
  # comment syntax of the file. A marker after code exempts that line only. A finding with no line is
  # never exempt, nor is one in a file that cannot be read: not exempting counts more, never less.

  alias DebtCeiling.{Files, Finding, Rule}

  @keys [:allowed_in, :exempt_marker]

  @doc false
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc false
  # The files that are not allowed.
  @spec allowed_out([String.t()], Rule.t()) :: [String.t()]
  def allowed_out(files, %Rule{allowed_in: []}), do: files

  def allowed_out(files, %Rule{allowed_in: globs}),
    do: Enum.reject(files, Files.glob_matcher(globs))

  @doc false
  # The findings that are not on an exempt line.
  @spec drop_exempt([Finding.t()], String.t(), Rule.t()) :: [Finding.t()]
  def drop_exempt(findings, _root, %Rule{exempt_marker: nil}), do: findings

  def drop_exempt(findings, root, %Rule{exempt_marker: marker}) do
    exempt =
      findings
      |> Enum.filter(&is_integer(&1.line))
      |> Enum.map(& &1.file)
      |> Enum.uniq()
      |> Map.new(&{&1, exempt_lines(Path.join(root, &1), marker)})

    Enum.reject(findings, fn %Finding{file: file, line: line} ->
      is_integer(line) and line in Map.get(exempt, file, [])
    end)
  end

  defp exempt_lines(path, marker) do
    case File.read(path) do
      {:ok, text} ->
        text
        |> :binary.split("\n", [:global])
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {line, number} -> lines_exempted(line, number, marker) end)
        |> MapSet.new()

      {:error, _reason} ->
        MapSet.new()
    end
  end

  defp lines_exempted(line, number, marker) do
    case :binary.match(line, marker) do
      :nomatch ->
        []

      {start, _length} ->
        if alone?(binary_part(line, 0, start)), do: [number, number + 1], else: [number]
    end
  end

  # Nothing before the marker but space and the comment's own characters.
  defp alone?(before), do: not Regex.match?(~r/[A-Za-z0-9]/, before)
end
