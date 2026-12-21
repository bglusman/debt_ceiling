defmodule DebtCeiling.Files do
  @moduledoc """
  Selects the files a rule looks at.

  A rule's own `paths` replace the config's (`paths: []` selects nothing). A configured path may be a
  directory, searched with the glob, or a single file, selected when its name matches the glob. The
  config's and the rule's `exclude` entries are combined: an entry without glob characters (`*?[{`)
  is a directory prefix, anything else is a glob matched against the whole path relative to the
  project root. Paths and excludes are normalized (`./lib`, `lib/`, `lib//x`).
  """

  alias DebtCeiling.{Config, Rule}

  @default_glob "**/*.{ex,exs}"
  @glob_chars ["*", "?", "[", "{"]

  @doc """
  Sorted project-relative paths under the rule's paths that match `glob`, minus the excludes.

  Like `Path.wildcard/2`, dotfiles and files under dot directories are skipped.
  """
  @spec for_rule(Config.t(), Rule.t(), String.t()) :: [String.t()]
  def for_rule(%Config{} = config, %Rule{} = rule, glob \\ @default_glob) do
    {globs, prefixes} =
      (config.exclude ++ rule.exclude)
      |> Enum.map(&normalize/1)
      |> Enum.split_with(&glob?/1)

    patterns = Enum.map(globs, &glob_to_regex/1)

    (rule.paths || config.paths)
    |> Enum.map(&normalize/1)
    |> Enum.flat_map(&select(config.root, &1, glob))
    |> Enum.uniq()
    |> Enum.reject(fn path ->
      under_prefix?(path, prefixes) or Enum.any?(patterns, &Regex.match?(&1, path))
    end)
    |> Enum.sort()
  end

  defp select(root, path, glob) do
    full = Path.join(root, path)

    if File.regular?(full) do
      name = Path.basename(path)
      if not hidden?(name) and Regex.match?(glob_to_regex(glob), name), do: [path], else: []
    else
      root
      |> escape()
      |> Path.join(Path.join(path, glob))
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, root))
    end
  end

  defp hidden?(name), do: String.starts_with?(name, ".")

  defp normalize(entry) do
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
  defp glob_to_regex(glob), do: Regex.compile!("^" <> to_regex(glob, 0) <> "$")

  defp to_regex("", _depth), do: ""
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
        "\\[" <> to_regex(rest, d)
    end
  end

  defp to_regex(<<c::utf8, rest::binary>>, d), do: Regex.escape(<<c::utf8>>) <> to_regex(rest, d)
end
