defmodule DebtCeiling.Compiler.AppTags do
  @moduledoc false
  # Reads the debt tags an app's calls can be calls of.

  alias DebtCeiling.{Calls, Join, Tags}
  alias DebtCeiling.Compiler.{App, Message, Messages}
  alias DebtCeiling.Tags.Tag

  @doc false
  # The tags in force: the doc tags of the app's modules and of the other modules that `records` call,
  # and the config's; with the messages about the doc tags.
  #
  # Also returned, by callee: the tags read from an umbrella app that this one does not declare, each with
  # its file and what to call that in a message. Such an app may be compiled later, so the tag may be gone.
  #
  # Modules of the project (the app and the umbrella's other apps it calls) without docs are an error:
  # their tags would read as none, and their calls as zero. Those of an undeclared app are a warning, as
  # an error would stop the compile that brings the docs.
  @spec read(App.t(), [Tag.t()], [Calls.t()]) ::
          {:ok, Join.tags(), %{String.t() => {String.t(), String.t()}}, [Message.t()]}
          | {:error, [Message.t(), ...]}
  def read(app, config_tags, records) do
    own = App.modules(app)
    named = callee_modules(records) ++ Enum.map(config_tags, &module(&1.target))
    deps = app |> App.dep_modules(named -- Enum.map(own, &elem(&1, 0))) |> one_each()
    beams = own ++ Enum.map(deps, fn {module, beam, _dep} -> {module, beam} end)

    with {:ok, index} <- Tags.index(beams, app.tags_cache),
         index = %{index | tags: mark_dependencies(index.tags, deps, App.siblings(app))},
         undeclared = App.undeclared(app),
         {[], no_docs} <- no_docs(app, own, deps, undeclared, MapSet.new(index.no_docs)),
         {:ok, tags} <- Join.tags(index, config_tags) do
      late = late(app, tags, for({module, _, dep} <- deps, dep in undeclared, do: {module, dep}))
      {:ok, tags, late, no_docs ++ tag_problems(app, index.tags, own)}
    else
      {:error, message} -> {:error, [Messages.problem(message)]}
      {errors, warnings} -> {:error, errors ++ warnings}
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

  defp callee_modules(records) do
    for %{calls: calls} <- records, %{callee: callee} <- calls, uniq: true do
      elem(callee, 0)
    end
  end

  # The errors and the warnings.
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
        %{Messages.no_docs(dep, modules) | severity: severity}
      end)

    own_messages =
      case own_missing do
        [] -> []
        ^own -> [Messages.no_docs(app.name, :all)]
        modules -> [Messages.no_docs(app.name, modules)]
      end

    Enum.split_with(own_messages ++ sibling_messages, &(&1.severity == :error))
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
