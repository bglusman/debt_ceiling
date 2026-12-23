defmodule DebtCeiling.Sources.Regex do
  @moduledoc """
  Counts matches of a regular expression in text files, one finding per match.

  Options:

    * `regex:` (required) - a `Regex`, which keeps its own flags, or a string compiled with
      `[:unicode]`. A string that does not compile, or an empty regex or string (it matches at every
      offset), is a config error. Either way the compiled regex is what the rule keeps.
    * `glob:` - which files to read, under the rule's paths (default `"**/*"`, every file). It is the
      source's `file_glob/1`: the runner selects the context's `files` with it, so the config's and the
      rule's `paths` and `exclude` apply.
    * `allowed_in:` - files (exact paths or globs) where nothing is counted.
    * `exempt_marker:` - a text, read as in pattern rules: on a line where a match starts it exempts
      that line only; on a line with no match it exempts the next line.
    * `message:` - the rule's message (see `DebtCeiling.Config`), which is also each finding's
      message (default: `match of regex ~r/.../`).

  A finding's `line` is the 1-based line where the match starts (so a match spanning lines is one
  finding), its `kind` is `:regex`, its `scope` is `nil` and its `key` is `[file]`. Two matches on a
  line are two findings.

  A file with a NUL byte in its first 8 KB is binary and always skipped. A file that is not valid
  UTF-8 fails the rule (`"<file>: not valid UTF-8"`) when the regex is unicode (a string regex, or
  one with the `u` flag), and is otherwise searched as raw bytes; narrow `glob:` to keep such files
  out of a unicode rule.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Files, Finding}
  alias DebtCeiling.Sources.OptionChecks

  @default_glob "**/*"
  @binary_probe 8192

  @impl true
  def id, do: :regex

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def option_keys, do: [:regex, :glob, :allowed_in, :exempt_marker]

  # Every match is debt, never a verdict on its own, so there is no signal policy.
  @impl true
  def policies, do: [:ceiling, :ledger]

  @impl true
  def file_glob(opts), do: Keyword.get(opts, :glob, @default_glob)

  @impl true
  def validate_opts(opts) do
    with {:ok, regex} <- fetch_regex(opts),
         :ok <- check_glob(opts),
         :ok <- OptionChecks.check_allowed_in(opts),
         :ok <- OptionChecks.check_string(opts, :exempt_marker),
         :ok <- OptionChecks.check_string(opts, :message) do
      {:ok, Keyword.put(opts, :regex, regex)}
    end
  end

  @impl true
  def explain(opts) do
    exempt =
      case opts[:exempt_marker] do
        nil ->
          "nothing (no exempt_marker)"

        marker ->
          "a match on a line that contains #{inspect(marker)}, or on the line after a line " <>
            "that contains it and no match."
      end

    Enum.join(
      [
        "Counts each match of #{describe(opts[:regex])} in files matching " <>
          "#{file_glob(opts)} under the rule's paths (one finding per " <>
          "match, at the line where it starts).",
        "Not counted in: #{OptionChecks.describe_allowed_in(opts)}",
        "Exempt: #{exempt}"
      ],
      "\n"
    )
  end

  @impl true
  def findings(%Context{} = ctx, opts) do
    with {:ok, opts} <- validate_opts(opts) do
      allowed? = Files.glob_matcher(Keyword.get(opts, :allowed_in, []))
      regex = opts[:regex]

      run = %{
        rule: ctx.rule.name,
        regex: regex,
        unicode?: :unicode in Regex.opts(regex),
        marker: opts[:exempt_marker],
        message: opts[:message] || "match of regex #{describe(regex)}"
      }

      ctx.files
      |> Enum.reject(allowed?)
      |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
        case file_findings(ctx.root, file, run) do
          {:ok, found} -> {:cont, {:ok, [found | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, per_file} ->
          {:ok, per_file |> Enum.reverse() |> Enum.concat()}

        error ->
          error
      end
    end
  end

  @flags %{
    caseless: "i",
    dotall: "s",
    multiline: "m",
    extended: "x",
    ungreedy: "U",
    firstline: "f"
  }

  # The regex as a sigil (`~r/.../u`), whichever Elixir version compiled it; `inspect/1` shows a
  # string-compiled regex as a `Regex.compile!/2` call on newer versions.
  defp describe(%Regex{} = regex) do
    case sigil_flags(Regex.opts(regex)) do
      {:ok, flags} -> "~r/#{String.replace(Regex.source(regex), "/", "\\/")}/#{flags}"
      :error -> inspect(regex)
    end
  end

  defp describe(other), do: inspect(other)

  defp sigil_flags(opts) do
    {unicode, rest} = Enum.split_with(opts, &(&1 in [:unicode, :ucp]))

    if Enum.all?(rest, &is_map_key(@flags, &1)),
      do: {:ok, if(unicode == [], do: "", else: "u") <> Enum.map_join(rest, &@flags[&1])},
      else: :error
  end

  # A unicode regex cannot search a file that is not valid UTF-8; counting it as zero would hide its
  # matches, so it fails the rule (as an Elixir file that is not UTF-8 fails a pattern rule).
  defp file_findings(root, file, run) do
    case File.read(Path.join(root, file)) do
      {:ok, content} ->
        cond do
          binary?(content) -> {:ok, []}
          run.unicode? and not String.valid?(content) -> {:error, "#{file}: not valid UTF-8"}
          true -> matches(content, file, run)
        end

      {:error, reason} ->
        {:error, "#{file}: cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp binary?(content) do
    probe = binary_part(content, 0, min(byte_size(content), @binary_probe))
    :binary.match(probe, <<0>>) != :nomatch
  end

  defp matches(content, file, run) do
    with {:ok, starts} <- starts(run.regex, content, file) do
      lines = lines_of(starts, content)
      exempt = exempt_lines(content, run.marker, MapSet.new(lines))

      {:ok,
       lines
       |> Enum.reject(&(&1 in exempt))
       |> Enum.map(fn line ->
         Finding.new(
           rule: run.rule,
           kind: :regex,
           file: file,
           line: line,
           message: run.message
         )
       end)}
    end
  end

  # The offset of every match. Not `Regex.scan/3`, which takes the limit PCRE gives up at for no match
  # and keeps quiet, so a file would count as having none, and every later match in it with it.
  defp starts(%Regex{re_pattern: pattern}, content, file) do
    case :re.run(content, pattern, [:global, :report_errors, {:capture, :first, :index}]) do
      {:match, matches} ->
        {:ok, for([{offset, _length}] <- matches, do: offset)}

      :nomatch ->
        {:ok, []}

      {:error, reason} ->
        {:error,
         "#{file}: the regex gave up on this file (#{limit(reason)}), so its matches cannot be " <>
           "counted; simplify the regex (nested or lazy quantifiers backtrack a lot) or exclude " <>
           "the file"}
    end
  end

  defp limit(:match_limit), do: "PCRE's match limit"
  defp limit(:match_limit_recursion), do: "PCRE's recursion limit"
  defp limit(other), do: inspect(other)

  # The 1-based line of each (ascending) byte offset, counting newlines between offsets once.
  defp lines_of(offsets, content) do
    {lines, _state} =
      Enum.map_reduce(offsets, {0, 1}, fn offset, {pos, line} ->
        line = line + count_newlines(content, pos, offset - pos)
        {line, {offset, line}}
      end)

    lines
  end

  defp count_newlines(_content, _pos, 0), do: 0

  defp count_newlines(content, pos, len),
    do: length(:binary.matches(binary_part(content, pos, len), "\n"))

  # As in pattern rules: a marker on a line where a match starts exempts that line only; a marker on a
  # line with no match exempts the next line.
  defp exempt_lines(_content, nil, _match_lines), do: MapSet.new()

  defp exempt_lines(content, marker, match_lines) do
    if MapSet.size(match_lines) == 0 do
      MapSet.new()
    else
      content
      |> :binary.split("\n", [:global])
      |> Enum.with_index(1)
      |> Enum.filter(fn {text, _line} -> :binary.match(text, marker) != :nomatch end)
      |> MapSet.new(fn {_text, line} ->
        if MapSet.member?(match_lines, line), do: line, else: line + 1
      end)
    end
  end

  defp fetch_regex(opts) do
    case Keyword.fetch(opts, :regex) do
      :error ->
        {:error, "regex is required: a Regex or a string"}

      {:ok, %Regex{} = regex} ->
        if Regex.source(regex) == "",
          do: {:error, "regex must not be empty: it matches at every offset"},
          else: {:ok, regex}

      {:ok, source} when is_binary(source) and source != "" ->
        compile(source)

      {:ok, other} ->
        {:error, "regex must be a Regex or a non-empty string, got: #{inspect(other)}"}
    end
  end

  defp compile(source) do
    case Regex.compile(source, [:unicode]) do
      {:ok, regex} ->
        {:ok, regex}

      {:error, {message, position}} ->
        {:error, "regex #{inspect(source)} does not compile: #{message} at position #{position}"}

      {:error, other} ->
        {:error, "regex #{inspect(source)} does not compile: #{inspect(other)}"}
    end
  end

  defp check_glob(opts) do
    case Keyword.fetch(opts, :glob) do
      :error ->
        :ok

      {:ok, glob} when is_binary(glob) and glob != "" ->
        with {:error, message} <- Files.validate_glob(glob), do: {:error, "glob: #{message}"}

      {:ok, other} ->
        {:error, "glob must be a non-empty string, got: #{inspect(other)}"}
    end
  end
end
