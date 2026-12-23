defmodule DebtCeiling.Files do
  @moduledoc false
  # Selects the files a rule looks at.
  #
  # A rule's own `paths` replace the config's (`paths: []` selects nothing). A configured path may be a
  # directory, searched with the glob, or a single file, selected when its name matches the glob's last
  # `/`-separated segment. The config's and the rule's `exclude` entries are combined: an entry without
  # glob characters (`*?[{`) is a directory prefix, anything else is a glob matched against the whole
  # path relative to the project root. Paths and excludes are normalized (`./lib`, `lib/`, `lib//x`).

  alias DebtCeiling.{Config, ManyFiles, Rule}

  @default_glob "**/*.{ex,exs}"
  @glob_chars ["*", "?", "[", "{"]

  @doc """
  Sorted project-relative paths under the rule's paths that match `glob`, minus the excludes.

  Dot files and dot directories are skipped when walking a directory (as `Path.wildcard/2` does); a
  file named directly in `paths` is always considered.
  """
  @spec for_rule(Config.t(), Rule.t(), String.t()) :: [String.t()]
  def for_rule(%Config{} = config, %Rule{} = rule, glob \\ @default_glob),
    do: for_rule(config, rule, glob, %{})

  @doc """
  `for_rule/3` for who has listed some of the paths already: `listed` has what `list/3` gave for them.
  """
  @spec for_rule(Config.t(), Rule.t(), String.t(), %{String.t() => [String.t()]}) :: [String.t()]
  def for_rule(%Config{} = config, %Rule{} = rule, glob, listed) do
    {globs, prefixes} =
      (config.exclude ++ rule.exclude)
      |> Enum.map(&normalize/1)
      |> Enum.split_with(&glob?/1)

    patterns = Enum.map(globs, &regex!/1)

    (rule.paths || config.paths)
    |> Enum.map(&normalize/1)
    |> Enum.flat_map(&(listed[&1] || list(config.root, &1, glob)))
    |> Enum.uniq()
    |> Enum.reject(fn path ->
      under_prefix?(path, prefixes) or Enum.any?(patterns, &Regex.match?(&1, path))
    end)
    |> Enum.sort()
  end

  @doc "The files that a normalized `path` selects: those in it that match `glob`, or the file it is."
  @spec list(String.t(), String.t(), String.t()) :: [String.t()]
  def list(root, path, glob) do
    full = Path.join(root, path)

    if File.regular?(full) do
      last_segment = glob |> String.split("/") |> List.last()
      if Regex.match?(regex!(last_segment), Path.basename(path)), do: [path], else: []
    else
      full |> walk(glob) |> Enum.map(&Path.relative_to(&1, root))
    end
  end

  # `Path.wildcard/2` asks for the names in every file it finds, as if it were a directory, and then each
  # is looked at again: with thousands of files that is most of what an idle `mix compile` pays.
  defp walk(directory, "**/*.ex"), do: elixir_files([directory])

  # The directory is a name, not a glob: `lib/[v1]` is that directory, not `lib/v`.
  defp walk(directory, glob) do
    directory
    |> escape()
    |> Path.join(glob)
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
  end

  # Links are followed. One to a directory above it ends when the system refuses the path.
  defp elixir_files([]), do: []

  defp elixir_files(directories) do
    found =
      for directory <- directories,
          {:ok, names} <- [File.ls(directory)],
          name <- names,
          not String.starts_with?(name, "."),
          do: Path.join(directory, name)

    types = for {path, {:ok, %File.Stat{type: type}}} <- ManyFiles.stats(found), do: {type, path}
    files = for {:regular, path} <- types, String.ends_with?(path, ".ex"), do: path
    files ++ elixir_files(for {:directory, path} <- types, do: path)
  end

  @doc """
  The rule's configured paths (its own `paths`, or the config's unless those are the defaults) that do
  not exist under the root, normalized and in the order given.
  """
  @spec missing_paths(Config.t(), Rule.t()) :: [String.t()]
  def missing_paths(%Config{} = config, %Rule{} = rule) do
    configured =
      case {rule.paths, config.default_paths?} do
        {nil, true} -> []
        {nil, false} -> config.paths
        {paths, _} -> paths
      end

    configured
    |> Enum.map(&normalize/1)
    |> Enum.uniq()
    |> Enum.reject(&File.exists?(Path.join(config.root, &1)))
  end

  @doc """
  Normalizes a configured path or exclude entry: `./lib/`, `lib//` and `lib` are all `lib`.

      iex> DebtCeiling.Files.normalize("./lib//x/")
      "lib/x"
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(entry) do
    case entry |> Path.split() |> Enum.reject(&(&1 in [".", "/"])) do
      [] -> ""
      segments -> Path.join(segments)
    end
  end

  defp glob?(entry), do: String.contains?(entry, @glob_chars)

  defp under_prefix?(path, prefixes),
    do: Enum.any?(prefixes, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  defp escape(path), do: String.replace(path, ~r/[\\*?\[\]{}]/, "\\\\\\0")

  # Glob to anchored regex: `**/` any directories (or none), `**` anything, `*` within a segment,
  # `?` one non-slash character, `{a,b}` alternatives, `[...]` a class.
  defp glob_to_regex(glob) do
    case Regex.compile("^" <> to_regex(glob, 0) <> "$") do
      {:ok, regex} -> {:ok, regex}
      {:error, {message, position}} -> {:error, "#{message} at position #{position}"}
      {:error, other} -> {:error, inspect(other)}
    end
  rescue
    e in ArgumentError -> {:error, e.message}
  end

  defp regex!(glob) do
    case glob_to_regex(glob) do
      {:ok, regex} -> regex
      {:error, reason} -> raise ArgumentError, "invalid glob #{inspect(glob)}: #{reason}"
    end
  end

  @doc "Checks that `glob` is well formed (balanced `{}` and `[]`, valid classes)."
  @spec validate_glob(String.t()) :: :ok | {:error, String.t()}
  def validate_glob(glob) do
    case glob_to_regex(glob) do
      {:ok, _regex} -> :ok
      {:error, reason} -> {:error, "invalid glob #{inspect(glob)}: #{reason}"}
    end
  end

  @doc """
  A predicate that is true for a project-relative path matching any of `globs`.

  Each glob is normalized like a configured path (`./lib/a.ex` is `lib/a.ex`); one without glob
  characters matches that exact path. Raises `ArgumentError` for an invalid glob, so check each with
  `validate_glob/1` first.
  """
  @spec glob_matcher([String.t()]) :: (String.t() -> boolean())
  def glob_matcher(globs) do
    regexes = Enum.map(globs, &(&1 |> normalize() |> regex!()))
    fn path -> Enum.any?(regexes, &Regex.match?(&1, path)) end
  end

  defp to_regex("", 0), do: ""
  defp to_regex("", _depth), do: raise(ArgumentError, "unclosed {")
  defp to_regex("**/" <> rest, d), do: "(?:.*/)?" <> to_regex(rest, d)
  defp to_regex("**" <> rest, d), do: ".*" <> to_regex(rest, d)
  defp to_regex("*" <> rest, d), do: "[^/]*" <> to_regex(rest, d)
  defp to_regex("?" <> rest, d), do: "[^/]" <> to_regex(rest, d)
  defp to_regex("{" <> rest, d), do: "(?:" <> to_regex(rest, d + 1)
  defp to_regex("}" <> rest, d) when d > 0, do: ")" <> to_regex(rest, d - 1)
  defp to_regex("," <> rest, d) when d > 0, do: "|" <> to_regex(rest, d)

  defp to_regex("[" <> rest, d) do
    case String.split(rest, "]", parts: 2) do
      [class, tail] ->
        class = String.replace_prefix(class, "!", "^")
        "[" <> String.replace(class, "\\", "\\\\") <> "]" <> to_regex(tail, d)

      [_] ->
        raise ArgumentError, "unclosed ["
    end
  end

  defp to_regex(<<c::utf8, rest::binary>>, d), do: Regex.escape(<<c::utf8>>) <> to_regex(rest, d)
end
