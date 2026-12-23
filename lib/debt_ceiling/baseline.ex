defmodule DebtCeiling.Baseline do
  @moduledoc false
  # The committed per-rule baseline file, `.debt_ceiling/<rule>.txt`.
  #
  # The file is built to merge cleanly: a static two-line header (`# rule:` and `# version:`), then one
  # sorted line per key, the key columns and the count separated by tabs. The total is the sum of the rows
  # and is computed on read, so there is no total line for two branches to conflict on. A rule at zero debt
  # keeps a header-only file. A row with the count 0 is kept: only a finding with `count: 0` makes one (a
  # debt tag with no calls), and it keeps its key's ceiling at 0. A key without findings has no row.

  alias DebtCeiling.{AtomicFile, Finding}

  @enforce_keys [:rule]
  defstruct [:rule, rows: %{}]

  @type t :: %__MODULE__{rule: atom(), rows: %{[String.t()] => non_neg_integer()}}

  @version 1
  @conflict_markers ["<<<<<<<", "=======", ">>>>>>>"]

  @doc "The sum of every row's count."
  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{rows: rows}), do: rows |> Map.values() |> Enum.sum()

  @dir ".debt_ceiling"

  @doc "The baseline file's path relative to the project root: `.debt_ceiling/<rule>.txt`."
  @spec relative_path(atom()) :: String.t()
  def relative_path(rule), do: "#{@dir}/#{rule}.txt"

  @doc "The baseline file's path under `root`."
  @spec path(String.t(), atom()) :: String.t()
  def path(root, rule), do: Path.join(root, relative_path(rule))

  @doc """
  Sums the findings' `count` by their `key`.

  A key whose findings all have the count 0 keeps a row of 0.
  """
  @spec from_findings(atom(), [Finding.t()]) :: t()
  def from_findings(rule, findings) do
    rows =
      Enum.reduce(findings, %{}, fn %Finding{key: key, count: count}, rows ->
        Map.update(rows, key, count, &(&1 + count))
      end)

    %__MODULE__{rule: rule, rows: rows}
  end

  @doc """
  The file's text: header, then rows sorted by key. A row with the count 0 is written: a version of this
  package before alpha.2 reads such a file as an error, never as a pass.

  Call `validate/1` first: a key the format cannot carry produces a file `parse/2` rejects or misreads.
  """
  @spec format(t()) :: String.t()
  def format(%__MODULE__{rule: rule, rows: rows}) do
    body =
      rows
      |> Enum.sort()
      |> Enum.map(fn {key, count} -> Enum.join(key ++ [count], "\t") <> "\n" end)

    IO.iodata_to_binary(["# rule: #{rule}\n# version: #{@version}\n", body])
  end

  @doc """
  Checks that every row can be written and read back.

  A count must be a non-negative integer.

  A key is a non-empty list of strings. A key column may not contain a tab, newline or carriage
  return, and its first column may not start with `#` (a comment) or a merge-conflict marker.
  """
  @spec validate(t()) :: :ok | {:error, String.t()}
  def validate(%__MODULE__{rule: rule, rows: rows}) do
    rows
    |> Enum.sort()
    |> Enum.find_value(:ok, fn {key, count} ->
      case row_problem(key, count) do
        nil -> nil
        problem -> {:error, "baseline for rule #{rule}: #{problem}"}
      end
    end)
  end

  defp row_problem(key, count) when is_integer(count) and count >= 0 do
    if problem = key_problem(key), do: "key #{inspect(key)} #{problem}"
  end

  defp row_problem(key, count),
    do: "key #{inspect(key)} has count #{inspect(count)}, not a non-negative integer"

  defp key_problem([]), do: "is empty"

  defp key_problem(key) when not is_list(key), do: "is not a non-empty list of strings"

  defp key_problem([first | _] = key) do
    cond do
      List.improper?(key) or not Enum.all?(key, &is_binary/1) ->
        "is not a non-empty list of strings"

      Enum.any?(key, &String.contains?(&1, ["\t", "\n", "\r"])) ->
        "contains a tab or line break, which the baseline format cannot hold"

      String.starts_with?(first, "#") ->
        "starts with #, which the baseline format reads as a comment"

      String.starts_with?(first, @conflict_markers) ->
        "starts with a merge-conflict marker, which the baseline format reserves"

      true ->
        nil
    end
  end

  @doc """
  Parses a baseline file's text for `rule`.

  Blank lines, a missing trailing newline, CRLF line ends and `#` comment lines are accepted. Returns
  `{:error, :conflict}` when any line starts with a merge-conflict marker, and `{:error, message}` for a
  header naming another rule, an unsupported version, a malformed count, or a duplicate key.
  """
  @spec parse(String.t(), atom()) :: {:ok, t()} | {:error, :conflict} | {:error, String.t()}
  def parse(text, rule) do
    lines =
      text
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.with_index(1)

    if Enum.any?(lines, fn {line, _} -> String.starts_with?(line, @conflict_markers) end) do
      {:error, :conflict}
    else
      parse_lines(lines, rule)
    end
  end

  defp parse_lines(lines, rule) do
    result =
      Enum.reduce_while(lines, {:ok, %{}}, fn {line, number}, {:ok, rows} ->
        case parse_line(line, rule, rows) do
          {:ok, rows} -> {:cont, {:ok, rows}}
          {:error, message} -> {:halt, {:error, "line #{number}: #{message}"}}
        end
      end)

    case result do
      {:ok, rows} -> {:ok, %__MODULE__{rule: rule, rows: rows}}
      {:error, _} = error -> error
    end
  end

  defp parse_line("", _rule, rows), do: {:ok, rows}

  defp parse_line("# rule: " <> name, rule, rows) do
    if name == to_string(rule),
      do: {:ok, rows},
      else: {:error, "header names rule #{inspect(name)}, expected #{inspect(to_string(rule))}"}
  end

  defp parse_line("# version: " <> version, _rule, rows) do
    if version == Integer.to_string(@version),
      do: {:ok, rows},
      else: {:error, "unsupported version #{inspect(version)}, expected #{@version}"}
  end

  defp parse_line("#" <> _comment, _rule, rows), do: {:ok, rows}

  defp parse_line(line, _rule, rows) do
    with {:ok, key, count} <- split_row(line) do
      if Map.has_key?(rows, key),
        do: {:error, "duplicate key #{inspect(key)}"},
        else: {:ok, Map.put(rows, key, count)}
    end
  end

  defp split_row(line) do
    case String.split(line, "\t") do
      [_count_only] ->
        {:error, "expected key columns and a count separated by tabs, got #{inspect(line)}"}

      columns ->
        {key, [count]} = Enum.split(columns, -1)

        if count =~ ~r/\A(0|[1-9][0-9]*)\z/,
          do: {:ok, key, String.to_integer(count)},
          else: {:error, "count must be a non-negative integer, got #{inspect(count)}"}
    end
  end

  @doc """
  Reads and parses a rule's baseline under `root`; `:missing` when the file does not exist. Error
  messages name the file relative to `root`.
  """
  @spec read(String.t(), atom()) :: {:ok, t()} | :missing | {:error, :conflict | String.t()}
  def read(root, rule) do
    rel = relative_path(rule)

    case File.read(Path.join(root, rel)) do
      {:ok, text} ->
        case parse(text, rule) do
          {:error, message} when is_binary(message) ->
            {:error, "#{rel}: #{message}; run mix debt_ceiling.update to write it again"}

          other ->
            other
        end

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:error, "cannot read #{rel}: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Writes the baseline under `root`, creating `.debt_ceiling/`. Refuses a baseline `validate/1`
  rejects. Error messages name paths relative to `root`.
  """
  @spec write(String.t(), t()) :: :ok | {:error, String.t()}
  def write(root, %__MODULE__{rule: rule} = baseline) do
    file = path(root, rule)

    with :ok <- validate(baseline),
         :ok <- mkdir(Path.join(root, @dir)) do
      remove_stale_temps(file)
      write_atomically(file, format(baseline), relative_path(rule))
    end
  end

  # A crash between the temporary write and the rename leaves the rule's temp file (`AtomicFile`)
  # behind; one older than a minute belongs to no running write, so the next write of the rule deletes
  # it.
  @stale_temp_seconds 60

  defp remove_stale_temps(file) do
    dir = Path.dirname(file)
    basename = Path.basename(file)
    cutoff = System.os_time(:second) - @stale_temp_seconds

    with {:ok, names} <- File.ls(dir) do
      for name <- names, AtomicFile.temp?(basename, name), path = Path.join(dir, name) do
        case File.stat(path, time: :posix) do
          {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < cutoff -> File.rm(path)
          _ -> :ok
        end
      end
    end

    :ok
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create #{@dir}: #{:file.format_error(reason)}"}
    end
  end

  # Writes beside the target and renames, so a crash never leaves a truncated baseline.
  defp write_atomically(file, text, rel) do
    case AtomicFile.write(file, text) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot write #{rel}: #{reason}"}
    end
  end
end
