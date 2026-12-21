defmodule DebtCeiling.Files do
  @moduledoc """
  Selects the files a rule looks at.

  A rule's own `paths` replace the config's. The config's and the rule's `exclude` entries are
  combined: an entry without glob characters (`*?[{`) is a directory prefix, anything else is a glob
  matched against the path relative to the project root.
  """

  alias DebtCeiling.{Config, Rule}

  @default_glob "**/*.{ex,exs}"
  @glob_chars ["*", "?", "[", "{"]

  @doc "Sorted project-relative paths under the rule's paths that match `glob`, minus the excludes."
  @spec for_rule(Config.t(), Rule.t(), String.t()) :: [String.t()]
  def for_rule(%Config{} = config, %Rule{} = rule, glob \\ @default_glob) do
    {globs, prefixes} =
      (config.exclude ++ rule.exclude)
      |> Enum.map(&String.trim_trailing(&1, "/"))
      |> Enum.split_with(&glob?/1)

    excluded = globs |> Enum.flat_map(&expand(config.root, &1)) |> MapSet.new()

    (rule.paths || config.paths)
    |> Enum.flat_map(&expand(config.root, Path.join(&1, glob)))
    |> Enum.uniq()
    |> Enum.reject(&(MapSet.member?(excluded, &1) or under_prefix?(&1, prefixes)))
    |> Enum.sort()
  end

  defp glob?(entry), do: String.contains?(entry, @glob_chars)

  defp under_prefix?(path, prefixes),
    do: Enum.any?(prefixes, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  # Expands `pattern` under `root`; the root itself is escaped so its characters are never globs.
  defp expand(root, pattern) do
    root
    |> escape()
    |> Path.join(pattern)
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp escape(path), do: String.replace(path, ~r/[\\*?\[\]{}]/, "\\\\\\0")
end
