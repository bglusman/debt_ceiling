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
  alias DebtCeiling.Runner.Once

  @default_glob "**/*.{ex,exs}"
  @glob_chars ["*", "?", "[", "{"]

  @doc """
  Sorted project-relative paths under the rule's paths that match `glob`, minus the excludes.

  Dot files and dot directories are skipped when walking a directory (as `Path.wildcard/2` does), and
  so are `deps` and `_build` directly under the project root, which a path of `.` would reach; a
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
      under_prefix?(path, prefixes) or Enum.any?(patterns, &glob_match?(&1, path))
    end)
    |> Enum.sort()
  end

  @doc """
  What `list/3` gives for each of the rule's paths, with the listing shared by the rules of a run.

  A directory is listed once with every file in it (`"**/*"`) per run, and each rule takes the files that
  match its own `glob` from that, the same files as `list/3`. A glob that reaches only a few directories
  deep, and a path that is a file, are listed as they are. Pass the result to `for_rule/4`. Without a run
  (`once` is nil) nothing is kept.
  """
  @spec listed(Config.t(), Rule.t(), String.t(), DebtCeiling.Runner.Once.t() | nil) :: %{
          String.t() => [String.t()]
        }
  def listed(%Config{root: root} = config, %Rule{} = rule, glob, once) do
    paths = Enum.map(rule.paths || config.paths, &normalize/1)

    Map.new(paths, fn path ->
      if levels(glob) == nil and not File.regular?(Path.join(root, path)) do
        all = Once.run(once, {:listing, root, path}, fn -> list(root, path, "**/*") end)
        {path, matching(all, path, glob)}
      else
        {path, list(root, path, glob)}
      end
    end)
  end

  # The files of a directory's listing that `list/3` would give for `glob`: it matches the path from the
  # directory.
  defp matching(all, path, glob) do
    regex = regex!(glob)
    prefix = if path == "", do: "", else: path <> "/"

    Enum.filter(all, &glob_match?(regex, String.replace_prefix(&1, prefix, "")))
  end

  defmodule Error do
    @moduledoc false
    # A directory or file that cannot be read: its files cannot be counted. The message names it.
    defexception [:message]
  end

  @doc """
  The files that a normalized `path` selects: those in it that match `glob`, or the file it is.

  Raises `DebtCeiling.Files.Error` for a directory that exists and cannot be read: its files would count
  as none. A link to a directory that was already walked (one to a directory above it, say) is not
  followed, so no file is listed twice. A path that does not exist selects nothing (`missing_paths/2`).
  """
  @spec list(String.t(), String.t(), String.t()) :: [String.t()]
  def list(root, path, glob) do
    full = Path.join(root, path)

    if File.regular?(full) do
      last_segment = glob |> String.split("/") |> List.last()
      if glob_match?(regex!(last_segment), Path.basename(path)), do: [path], else: []
    else
      full |> walk(glob, root) |> Enum.map(&Path.relative_to(&1, root))
    end
  end

  # Not `Path.wildcard/2`, which gives nothing for a directory it cannot read, and follows a link to a
  # directory above it until the system refuses the path. It also asks for the names in every file it
  # finds, as if it were a directory, and then each is looked at again: with thousands of files that is
  # most of what an idle `mix compile` pays.
  #
  # Dot files and directories are not looked at, as there. The glob is matched against the path from the
  # directory, so `lib/[v1]` is that directory, not `lib/v`.
  defp walk(directory, glob, root) do
    directory = Path.expand(directory)
    matches? = matcher(glob, directory)
    walked = MapSet.new(for dir <- self_and_parents(directory), key = directory_key(dir), do: key)

    for file <- elixir_files([directory], levels(glob), walked, root), matches?.(file), do: file
  end

  defp matcher("**/*.ex", _directory), do: &String.ends_with?(&1, ".ex")

  defp matcher(glob, directory) do
    regex = regex!(glob)
    &glob_match?(regex, Path.relative_to(&1, directory))
  end

  # How many directories deep a glob may match: no limit with `**`, or with `{` and a `/`.
  defp levels(glob) do
    if String.contains?(glob, "**") or
         (String.contains?(glob, "{") and String.contains?(glob, "/")),
       do: nil,
       else: length(String.split(glob, "/")) - 1
  end

  defp self_and_parents(directory) do
    parent = Path.dirname(directory)
    if parent == directory, do: [directory], else: [directory | self_and_parents(parent)]
  end

  # Who a directory is, whatever it is called: `{device, inode}`. Not known (nil) where there are no inodes.
  defp directory_key(directory) do
    case ManyFiles.stat(directory) do
      {:ok, %File.Stat{inode: inode, major_device: device}} when inode != 0 -> {device, inode}
      _ -> nil
    end
  end

  defp elixir_files([], _levels, _walked, _root), do: []

  defp elixir_files(directories, levels, walked, root) do
    found =
      for directory <- directories,
          name <- names(directory, root),
          not String.starts_with?(name, "."),
          do: Path.join(directory, name)

    stats = for {path, stat} <- ManyFiles.stats(found), do: {path, stat(stat, path, root)}
    files = for {path, %File.Stat{type: :regular}} <- stats, do: path

    if levels == 0 do
      files
    else
      {next, walked} =
        unwalked(for({path, %File.Stat{type: :directory} = s} <- stats, do: {path, s}), walked)

      files ++ elixir_files(next, levels && levels - 1, walked, root)
    end
  end

  defp unwalked(directories, walked) do
    Enum.reduce(directories, {[], walked}, fn {path, stat}, {next, walked} ->
      key = if stat.inode != 0, do: {stat.major_device, stat.inode}

      if key != nil and key in walked,
        do: {next, walked},
        else: {next ++ [path], if(key, do: MapSet.put(walked, key), else: walked)}
    end)
  end

  defp names(directory, root) do
    case File.ls(directory) do
      {:ok, names} -> names |> without_build_output(directory, root) |> Enum.sort()
      {:error, :enoent} -> []
      {:error, reason} -> unreadable(directory, root, reason)
    end
  end

  # `paths: ["."]` selects the project, not the code of its dependencies and its build.
  defp without_build_output(names, directory, root) do
    if Path.expand(directory) == Path.expand(root),
      do: Enum.reject(names, &(&1 in ["deps", "_build"])),
      else: names
  end

  # A link to nothing is not a file; what cannot be looked at otherwise is not known to be none.
  defp stat({:ok, %File.Stat{} = stat}, _path, _root), do: stat
  defp stat({:error, :enoent}, _path, _root), do: nil
  defp stat({:error, reason}, path, root), do: unreadable(path, root, reason)

  defp unreadable(path, root, reason) do
    raise Error,
          "cannot read #{Path.relative_to(path, Path.expand(root))}: " <>
            "#{:file.format_error(reason)}, so the files in it cannot be counted"
  end

  @doc """
  Whether the rule's paths are there: `:ok`, or the error that fails the rule. A configured path
  (`missing_paths/2`) that does not exist is one; so is the default paths, none of which exists (the
  rule would count nothing, and a branch that renames `lib` would pass for having no debt).
  """
  @spec check_paths(Config.t(), Rule.t()) :: :ok | {:error, String.t()}
  def check_paths(%Config{} = config, %Rule{} = rule) do
    case missing_paths(config, rule) do
      [] when rule.paths == nil and config.default_paths? ->
        if Enum.any?(config.paths, &File.exists?(Path.join(config.root, &1))),
          do: :ok,
          else:
            {:error,
             "none of the default paths exists (#{default_paths_text(config)}): set paths: in " <>
               ".debt_ceiling.exs"}

      [] ->
        :ok

      [path] ->
        {:error, "configured path #{path} does not exist"}

      paths ->
        {:error, "configured paths #{Enum.join(paths, ", ")} do not exist"}
    end
  end

  # An umbrella's defaults are the `lib` of its apps, not `lib`.
  defp default_paths_text(%Config{root: root} = config) do
    case Config.apps_dir(root) do
      {:ok, {:umbrella, dir}} -> Path.join(dir, "*/lib")
      _ -> Enum.join(config.paths, ", ")
    end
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

  # `Regex.match?/2`, which takes the limit PCRE gives up at for no match: a path that an exclude should
  # remove, or a glob should select, would pass for one that it does not.
  defp glob_match?(%Regex{re_pattern: pattern} = regex, subject) do
    case :re.run(subject, pattern, [:report_errors, {:capture, :none}]) do
      :match ->
        true

      :nomatch ->
        false

      {:error, _limit} ->
        raise Error,
              "the glob #{inspect(Regex.source(regex))} gave up on #{inspect(subject)} (PCRE's " <>
                "limit), so it cannot say whether it matches; simplify it"
    end
  end

  defp glob?(entry), do: String.contains?(entry, @glob_chars)

  defp under_prefix?(path, prefixes),
    do: Enum.any?(prefixes, &(path == &1 or String.starts_with?(path, &1 <> "/")))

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
    fn path -> Enum.any?(regexes, &glob_match?(&1, path)) end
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
  defp to_regex(_not_utf8, _depth), do: raise(ArgumentError, "not valid UTF-8")
end
