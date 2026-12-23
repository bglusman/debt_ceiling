defmodule DebtCeiling.Compiler.App do
  @moduledoc false
  # The Mix project being compiled (in an umbrella, one of its apps), as the `:debt_ceiling` compiler
  # sees it: where its source, its compiled modules and the compiler's own files are.
  #
  # The compiler's files sit under `_build/<env>/debt_ceiling/`: the call records in `calls/`, shared by
  # an umbrella's apps, and in `apps/` each app's manifest and tag cache.

  alias DebtCeiling.{Config, Files, Rule}
  alias DebtCeiling.Calls.Paths

  @enforce_keys [:name, :root, :dir, :source_paths, :calls_dir, :manifest, :tags_cache]
  # `ebin` is where the app's `.beam` files are (nil: not known).
  defstruct @enforce_keys ++ [ebin: nil]

  @type t :: %__MODULE__{
          name: atom(),
          root: Path.t(),
          dir: Path.t(),
          source_paths: [String.t()],
          calls_dir: Path.t(),
          manifest: Path.t(),
          tags_cache: Path.t(),
          ebin: Path.t() | nil
        }

  @doc false
  # The current Mix project. `source_paths` are its `elixirc_paths`, relative to the root (`""` is the
  # root itself); those outside the root have no call records and are left out.
  @spec current() :: t()
  def current do
    root = Paths.root()
    config = Mix.Project.config()
    calls_dir = Paths.calls_dir()
    files = Path.join([Path.dirname(calls_dir), "apps", to_string(config[:app])])

    %__MODULE__{
      name: config[:app],
      root: root,
      dir: File.cwd!(),
      source_paths: Enum.flat_map(config[:elixirc_paths], &relative(&1, root)),
      calls_dir: calls_dir,
      manifest: files <> ".manifest",
      tags_cache: files <> ".tags",
      ebin: Path.expand(Mix.Project.compile_path())
    }
  end

  defp relative(path, root) do
    case Paths.relative(path, root) do
      {:ok, rel} -> [rel]
      :error -> if Path.expand(path) == root, do: [""], else: []
    end
  end

  @glob "**/*.ex"

  @doc false
  # The files in each of the app's source paths, relative to the root.
  @spec listed(t()) :: %{String.t() => [String.t()]}
  def listed(%__MODULE__{root: root, source_paths: paths}),
    do: Map.new(paths, &{&1, Files.list(root, &1, @glob)})

  @doc false
  # Every file the app compiles, relative to the root.
  @spec files(t()) :: [String.t()]
  def files(%__MODULE__{} = app), do: app |> listed() |> all()

  @doc false
  # Those in what `listed/1` gave.
  @spec all(%{String.t() => [String.t()]}) :: [String.t()]
  def all(listed), do: listed |> Map.values() |> Enum.concat() |> Enum.uniq() |> Enum.sort()

  @doc false
  # The files the app compiles that the rule counts, relative to the root. Only the app's own
  # directories are walked, not the whole umbrella for each of its apps, and those in `listed` not again.
  @spec files(t(), Config.t(), Rule.t(), %{String.t() => [String.t()]}) :: [String.t()]
  def files(%__MODULE__{} = app, config, rule, listed \\ %{}) do
    counted = Enum.map(rule.paths || config.paths, &Files.normalize/1)

    paths =
      for path <- counted,
          own <- app.source_paths,
          both = narrower(path, own),
          uniq: true,
          do: both

    Files.for_rule(config, %{rule | paths: paths}, @glob, listed)
  end

  # Of two directories, the one inside the other.
  defp narrower(a, b) do
    cond do
      inside?(a, b) -> a
      inside?(b, a) -> b
      true -> nil
    end
  end

  defp inside?(path, dir), do: List.starts_with?(Path.split(path), Path.split(dir))

  @doc false
  # The rule's files that the Elixir compiler may compile.
  @spec source_files(Config.t(), Rule.t()) :: [String.t()]
  def source_files(config, rule), do: Files.for_rule(config, rule, @glob)

  @doc false
  # Whether a file (relative to the root) is in the app's source paths.
  @spec source?(t(), String.t()) :: boolean()
  def source?(%__MODULE__{} = app, file), do: Enum.any?(app.source_paths, &inside?(file, &1))

  @doc false
  # The app's compiled modules, each with its `.beam` file.
  @spec modules(t()) :: [{module(), Path.t()}]
  def modules(%__MODULE__{}), do: beams(Mix.Project.compile_path(), fn _name -> true end)

  @doc false
  # Those of `modules` that belong to the app's dependencies or to another app of the umbrella, declared
  # as a dependency or not, each with its `.beam` file and that app's name, the declared ones first.
  # Elixir's and Erlang's own modules are in none. The build may have more packages, but only an app
  # that declares one knows that it is not left from before.
  @spec dep_modules(t(), [module()]) :: [{module(), Path.t(), String.t()}]
  def dep_modules(%__MODULE__{}, []), do: []

  def dep_modules(%__MODULE__{} = app, modules) do
    wanted = MapSet.new(modules, &Atom.to_string/1)
    lib = Path.join(Mix.Project.build_path(), "lib")

    for dep <- declared() ++ undeclared(app),
        {module, beam} <- beams(Path.join([lib, dep, "ebin"]), &(&1 in wanted)),
        do: {module, beam, dep}
  end

  defp declared,
    do: Enum.sort(for {dep, _path} <- Mix.Project.deps_paths(), do: to_string(dep))

  @doc false
  # The other apps of the umbrella that are not dependencies of this one, so that Mix may compile them
  # after it: what their compiled modules say may be out of date.
  @spec undeclared(t()) :: [String.t()]
  def undeclared(%__MODULE__{} = app), do: siblings(app) -- declared()

  defp beams(ebin, wanted?) do
    ebin = Path.expand(ebin)

    case File.ls(ebin) do
      {:ok, names} ->
        # Dependencies have thousands of modules, few of them wanted.
        wanted =
          for file <- names,
              String.ends_with?(file, ".beam"),
              name = binary_part(file, 0, byte_size(file) - byte_size(".beam")),
              wanted?.(name),
              do: name

        for name <- Enum.sort(wanted) do
          # debt_ceiling:ok - the name of a compiled module, so an atom the build has anyway.
          {String.to_atom(name), Path.join(ebin, name <> ".beam")}
        end

      {:error, _} ->
        []
    end
  end

  @doc false
  # The other apps of the umbrella, by name (their directories').
  @spec siblings(t()) :: [String.t()]
  def siblings(%__MODULE__{dir: root, root: root}), do: []

  def siblings(%__MODULE__{dir: dir}) do
    apps = Path.dirname(dir)

    case File.ls(apps) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            name != Path.basename(dir),
            File.regular?(Path.join([apps, name, "mix.exs"])),
            do: String.downcase(name)

      {:error, _} ->
        []
    end
  end

  @doc false
  # Those of `files` that no app compiles in this environment (its `elixirc_paths` leave out
  # `test/support`, say). None of them is in the app's own source paths; `checked` has those of the
  # other apps that this run of Mix is done with. Until then an app may compile what is in its
  # directory, and any app what is in none.
  @spec uncompiled(t(), [String.t()], %{String.t() => [String.t()]}) :: [String.t()]
  def uncompiled(%__MODULE__{} = app, files, checked) do
    siblings = siblings(app)
    apps = Path.split(Path.relative_to(Path.dirname(app.dir), app.root))
    sources = checked |> Map.values() |> Enum.concat()

    Enum.filter(files, fn file ->
      directory = file |> Path.split() |> Enum.drop(length(apps)) |> List.first("")
      name = if List.starts_with?(Path.split(file), apps), do: String.downcase(directory)

      may_compile =
        cond do
          name == String.downcase(Path.basename(app.dir)) -> []
          name in siblings -> [name]
          true -> siblings
        end

      Enum.all?(may_compile, &is_map_key(checked, &1)) and
        not Enum.any?(sources, &inside?(file, &1))
    end)
  end

  @doc false
  # The manifests of the umbrella's other apps.
  @spec other_manifests(t()) :: [Path.t()]
  def other_manifests(%__MODULE__{manifest: own} = app) do
    dir = Path.dirname(own)

    for name <- siblings(app),
        path = Path.join(dir, name <> Path.extname(own)),
        File.regular?(path),
        do: path
  end
end
