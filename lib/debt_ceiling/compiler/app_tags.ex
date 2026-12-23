defmodule DebtCeiling.Compiler.AppTags do
  @moduledoc false
  # Reads the debt tags an app's calls can be calls of.

  alias DebtCeiling.{Baseline, Join, Tags}
  alias DebtCeiling.Compiler.{App, Message, Messages}
  alias DebtCeiling.Tags.Tag

  @config ".debt_ceiling.exs"

  @typedoc "An app with modules whose docs, and so whose tags, are missing, and the message about it."
  @type no_docs :: {String.t(), Message.t()}

  @doc false
  # `read_all/4` for a count, which would be too low without some of the tags.
  #
  # Modules of the project (the app and the umbrella's other apps it calls) without docs are an error:
  # their tags would read as none, and their calls as zero. Those of an undeclared app are a warning, as
  # an error would stop the compile that brings the docs. `unread` are the packages' modules, called or
  # tagged by the config, whose docs are missing without being an error, each with its package.
  @spec read(App.t(), [Tag.t()], [module()], [String.t()]) ::
          {:ok, %{tags: Join.tags(), unread: [{module(), String.t()}]}}
          | {:error, [Message.t(), ...]}
  def read(app, config_tags, called, baseline_tags) do
    with {:ok, %{no_docs: no_docs} = read} <-
           read_docs(app, config_tags, called, baseline_tags, true) do
      case no_docs |> Enum.map(&elem(&1, 1)) |> Enum.split_with(&(&1.severity == :error)) do
        {[], _warnings} -> {:ok, Map.take(read, [:tags, :unread])}
        {errors, warnings} -> {:error, errors ++ warnings}
      end
    end
  end

  @doc false
  # The doc tags, by name, that a committed baseline has, from what `Baseline.read/2` gave.
  @spec baseline_tags({:ok, Baseline.t()} | :missing | {:error, term()}) :: [String.t()]
  def baseline_tags({:ok, %Baseline{rows: rows}}) do
    for {[file, _, callee] = key, _count} <- rows,
        Join.tag_key?(key),
        file != @config,
        do: callee
  end

  def baseline_tags(_no_baseline), do: []

  @doc false
  # The tags in force: the doc tags of the app's modules and of the other modules that the app calls
  # (`called`), and the config's; with the messages about the doc tags, those about missing docs apart.
  #
  # Most packages without docs have no tags either: one is only named when `baseline_tags` has a tag of
  # a module that is called.
  #
  # Also returned, by callee: the tags read from an umbrella app that this one does not declare, each with
  # its file and what to call that in a message. Such an app may be compiled later, so the tag may be gone.
  @spec read_all(App.t(), [Tag.t()], [module()], [String.t()]) ::
          {:ok, Join.tags(), %{String.t() => {String.t(), String.t()}}, [no_docs()],
           [Message.t()]}
          | {:error, [Message.t(), ...]}
  def read_all(app, config_tags, called, baseline_tags) do
    with {:ok, read} <- read_docs(app, config_tags, called, baseline_tags, false),
         do: {:ok, read.tags, read.late, read.no_docs, read.messages}
  end

  defp read_docs(app, config_tags, called, baseline_tags, all_compiled?) do
    own = App.modules(app)
    named = called ++ Enum.map(config_tags, &module(&1.target))
    deps = app |> App.dep_modules(named -- Enum.map(own, &elem(&1, 0))) |> one_each()
    beams = own ++ Enum.map(deps, fn {module, beam, _dep} -> {module, beam} end)

    with {:ok, index} <- Tags.index(beams, app.tags_cache),
         index = %{index | tags: mark_dependencies(index.tags, deps, App.siblings(app))},
         {:ok, tags} <- Join.tags(index, config_tags) do
      undeclared = App.undeclared(app)
      missing = MapSet.new(index.no_docs)
      expected = fn -> Enum.reject(baseline_tags, &covered?(&1, config_tags)) end

      no_docs =
        no_docs(app, own, deps, undeclared, missing) ++
          lost(app, deps, missing, expected) ++
          vanished(all_compiled?, called, beams, expected)

      late = late(app, tags, for({module, _, dep} <- deps, dep in undeclared, do: {module, dep}))

      {:ok,
       %{
         tags: tags,
         late: late,
         no_docs: no_docs,
         messages: tag_problems(app, index.tags, own),
         unread: unread(app, deps, missing)
       }}
    else
      {:error, message} -> {:error, [Messages.problem(message)]}
    end
  end

  # The umbrella's other apps are the project, not its dependencies.
  defp mark_dependencies(tags, deps, siblings) do
    modules =
      for {module, _beam, dep} <- deps, dep not in siblings, into: MapSet.new(), do: module

    Map.new(tags, fn {target, tag} ->
      {target, %{tag | dependency?: module(target) in modules}}
    end)
  end

  # A module that moved to another app stays in its old app's directory until that is compiled again.
  defp one_each(deps) do
    deps
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn
      {_module, [only]} -> only
      {_module, [first | _] = found} -> Enum.find(found, first, &Tags.source?(elem(&1, 1)))
    end)
  end

  # Without a file to name, the message names the app.
  defp late(app, tags, undeclared) do
    apps = Map.new(undeclared)

    for {_target, %{source: source} = tag} <- tags,
        source != :config,
        name = apps[module(tag.target)],
        into: %{} do
      file = Join.tag_file(tag, app.root)
      there? = file != nil and File.regular?(Path.join(app.root, file))
      {Join.callee_name(tag.target), {file || name, if(there?, do: file, else: name)}}
    end
  end

  # The app itself comes first.
  defp no_docs(app, own, deps, undeclared, no_docs) do
    own = for {module, _beam} <- own, elixir?(module), do: module
    own_missing = Enum.filter(own, &(&1 in no_docs))
    siblings = App.siblings(app)

    sibling_messages =
      deps
      |> Enum.filter(fn {module, _beam, dep} ->
        dep in siblings and module in no_docs and elixir?(module)
      end)
      |> Enum.group_by(&elem(&1, 2), &elem(&1, 0))
      |> Enum.map(fn {dep, modules} ->
        severity = if dep in undeclared, do: :warning, else: :error
        {dep, %{Messages.no_docs(dep, modules) | severity: severity}}
      end)

    own_messages =
      case own_missing do
        [] -> []
        ^own -> [{to_string(app.name), Messages.no_docs(app.name, :all)}]
        modules -> [{to_string(app.name), Messages.no_docs(app.name, modules)}]
      end

    own_messages ++ sibling_messages
  end

  defp unread(app, deps, no_docs) do
    siblings = App.siblings(app)

    for {module, _beam, dep} <- deps,
        dep not in siblings and module in no_docs and elixir?(module),
        do: {module, dep}
  end

  # Whether the config tags what a tag's name says, or its whole module.
  defp covered?(name, config_tags) do
    Enum.any?(config_tags, fn %{target: target} ->
      Join.callee_name(target) == name or (is_atom(target) and of?(name, target))
    end)
  end

  # The packages without docs that have some of the `expected` tags.
  defp lost(app, deps, no_docs, expected) do
    siblings = App.siblings(app)

    case for {module, _, dep} <- deps,
             dep not in siblings and module in no_docs,
             do: {module, dep} do
      [] ->
        []

      unread ->
        expected = expected.()

        unread
        |> Enum.filter(fn {module, _dep} -> Enum.any?(expected, &of?(&1, module)) end)
        |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
        |> Enum.map(fn {dep, modules} -> {dep, Messages.no_package_docs(dep, modules)} end)
    end
  end

  # The called modules that the baseline has tags of, and that have no `.beam` anywhere: a count made
  # without them would see those tags as removed, lower the baseline and let new calls through. Nothing
  # else says so: a dependency's beam that was deleted is not compiled again by the project's compile.
  # Only a count that follows a whole compile can say it: during one, an app's modules may not be there
  # yet.
  defp vanished(false, _called, _beams, _expected), do: []

  defp vanished(true, called, beams, expected) do
    case expected.() do
      [] ->
        []

      names ->
        found = MapSet.new(beams, &elem(&1, 0))
        candidates = MapSet.new(Enum.flat_map(names, &candidates/1))

        lost =
          for module <- Enum.uniq(called),
              module in candidates,
              module not in found,
              Enum.any?(names, &of?(&1, module)),
              :code.which(module) == :non_existing,
              do: module

        if lost == [], do: [], else: [{"beams", Messages.no_beams(Enum.sort(lost))}]
    end
  end

  # The modules a tag's name may be of: `A.B.fun/1` is of `A.B.fun`, `A.B` or `A`.
  defp candidates(":" <> _erlang), do: []

  defp candidates(name) do
    parts = name |> String.replace(~r{/\d+\z}, "") |> String.split(".")

    for count <- 1..length(parts)//1, do: Module.concat(Enum.take(parts, count))
  end

  # Whether a tag's name is the module's or one of its functions', not that of a module nested in it.
  defp of?(name, module) do
    case String.split(name, inspect(module), parts: 2) do
      ["", ""] -> true
      ["", "." <> function] -> not String.match?(function, ~r/\A[A-Z]/)
      _ -> false
    end
  end

  # An Erlang module may have no docs whatever the options.
  defp elixir?(module), do: String.starts_with?(Atom.to_string(module), "Elixir.")

  defp tag_problems(app, tags, own) do
    own = MapSet.new(own, &elem(&1, 0))

    for({_target, %{problems: [_ | _]} = tag} <- tags, module(tag.target) in own, do: tag)
    |> Enum.sort_by(&{&1.file, &1.line})
    |> Enum.map(&Messages.tag_problems(&1, app.root))
  end

  defp module({module, _fun, _arity}), do: module
  defp module(module), do: module
end
