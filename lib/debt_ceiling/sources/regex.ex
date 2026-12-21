defmodule DebtCeiling.Sources.Regex do
  @moduledoc """
  Counts matches of a regular expression in text files, one finding per match.

  Options:

    * `regex:` (required) - a `Regex`, which keeps its own flags, or a string compiled with
      `[:unicode]`. A string that does not compile, or an empty one (it matches at every offset), is a config error. Either way the compiled regex
      is what the rule keeps.
    * `glob:` - which files to read, under the rule's paths (default `"**/*"`, every file). The
      context's `files` are ignored: they are selected for Elixir source, and this source selects its
      own with `DebtCeiling.Files.for_rule/3` so the config's and the rule's `paths` and `exclude`
      still apply.
    * `allowed_in:` - files (exact paths or globs) where nothing is counted.
    * `exempt_marker:` - a text: a match is not counted when the marker appears on the match's line
      or on the line directly above.
    * `message:` - the finding message (default: `match of regex ~r/.../`).

  A finding's `line` is the 1-based line where the match starts (so a match spanning lines is one
  finding), its `kind` is `:regex`, its `scope` is `nil` and its `key` is `[file]`. Two matches on a
  line are two findings.

  A file with a NUL byte in its first 8 KB is binary and always skipped. A file that is not valid
  UTF-8 is skipped when the regex is unicode (a string regex, or one with the `u` flag), and
  otherwise searched as raw bytes.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Files, Finding}

  @default_glob "**/*"
  @binary_probe 8192

  @impl true
  def id, do: :regex

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def option_keys, do: [:regex, :glob, :allowed_in, :exempt_marker]

  @impl true
  def validate_opts(opts) do
    with {:ok, regex} <- fetch_regex(opts),
         :ok <- check_glob(opts),
         :ok <- check_allowed_in(Keyword.get(opts, :allowed_in, [])),
         :ok <- check_string(opts, :exempt_marker),
         :ok <- check_string(opts, :message) do
      {:ok, Keyword.put(opts, :regex, regex)}
    end
  end

  @impl true
  def explain(opts) do
    exempt =
      case opts[:exempt_marker] do
        nil -> "nothing (no exempt_marker)"
        marker -> "a match on a line that contains #{inspect(marker)}, or on the line after one."
      end

    allowed =
      case Keyword.get(opts, :allowed_in, []) do
        [] -> "(no files)"
        globs -> Enum.join(globs, ", ")
      end

    Enum.join(
      [
        "Counts each match of #{describe(opts[:regex])} in files matching " <>
          "#{Keyword.get(opts, :glob, @default_glob)} under the rule's paths (one finding per " <>
          "match, at the line where it starts).",
        "Not counted in: #{allowed}",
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

      ctx.config
      |> Files.for_rule(ctx.rule, Keyword.get(opts, :glob, @default_glob))
      |> Enum.reject(allowed?)
      |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
        case file_findings(ctx.root, file, run) do
          {:ok, found} -> {:cont, {:ok, [found | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, per_file} ->
          {:ok, per_file |> Enum.reverse() |> Enum.concat() |> Finding.assign_fingerprints()}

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
    flags =
      case Regex.opts(regex) do
        flags when is_binary(flags) -> {:ok, flags}
        opts -> sigil_flags(opts)
      end

    case flags do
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

  defp file_findings(root, file, run) do
    case File.read(Path.join(root, file)) do
      {:ok, content} ->
        if searchable?(content, run.unicode?),
          do: {:ok, matches(content, file, run)},
          else: {:ok, []}

      {:error, reason} ->
        {:error, "#{file}: cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp searchable?(content, unicode?) do
    probe = binary_part(content, 0, min(byte_size(content), @binary_probe))
    :binary.match(probe, <<0>>) == :nomatch and (not unicode? or String.valid?(content))
  end

  defp matches(content, file, run) do
    starts =
      for [{offset, _length} | _] <- Regex.scan(run.regex, content, return: :index), do: offset

    exempt = exempt_lines(content, run.marker, starts)

    starts
    |> lines_of(content)
    |> Enum.reject(&(&1 in exempt))
    |> Enum.map(fn line ->
      Finding.new(
        rule: run.rule,
        kind: :regex,
        file: file,
        line: line,
        message: run.message
      )
    end)
  end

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

  # Lines carrying the marker, plus the line below each: a match on either is exempt.
  defp exempt_lines(_content, nil, _starts), do: MapSet.new()
  defp exempt_lines(_content, _marker, []), do: MapSet.new()

  defp exempt_lines(content, marker, _starts) do
    content
    |> :binary.split("\n", [:global])
    |> Enum.with_index(1)
    |> Enum.filter(fn {text, _line} -> :binary.match(text, marker) != :nomatch end)
    |> Enum.flat_map(fn {_text, line} -> [line, line + 1] end)
    |> MapSet.new()
  end

  defp fetch_regex(opts) do
    case Keyword.fetch(opts, :regex) do
      :error ->
        {:error, "regex is required: a Regex or a string"}

      {:ok, %Regex{} = regex} ->
        {:ok, regex}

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

  defp check_allowed_in(globs) do
    if is_list(globs) and Enum.all?(globs, &is_binary/1) do
      Enum.find_value(globs, :ok, fn glob ->
        case Files.validate_glob(glob) do
          :ok -> nil
          {:error, message} -> {:error, "allowed_in: #{message}"}
        end
      end)
    else
      {:error, "allowed_in must be a list of strings, got: #{inspect(globs)}"}
    end
  end

  defp check_string(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, value} when is_binary(value) and value != "" -> :ok
      {:ok, value} -> {:error, "#{key} must be a non-empty string, got: #{inspect(value)}"}
    end
  end
end
