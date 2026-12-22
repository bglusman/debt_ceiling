defmodule DebtCeiling.Compiler.AppTags do
  @moduledoc false
  # Reads the debt tags an app's calls can be calls of.

  alias DebtCeiling.{Calls, Join, Tags}
  alias DebtCeiling.Compiler.{App, Message, Messages}
  alias DebtCeiling.Tags.Tag

  @doc false
  # The tags in force: the doc tags of the app's modules and of the other modules that
  # `records` call, and
  # the config's; with the messages about the doc tags. Modules of the project (the app and the umbrella's other apps it calls) without docs are an
  # error: their tags would read as none, and their calls as zero.
  @spec read(App.t(), [Tag.t()], [Calls.t()]) ::
          {:ok, Join.tags(), [Message.t()]} | {:error, [Message.t(), ...]}
  def read(app, config_tags, records) do
    own = App.modules(app)
    named = callee_modules(records) ++ Enum.map(config_tags, &module(&1.target))
    deps = App.dep_modules(app, named -- Enum.map(own, &elem(&1, 0)))
    beams = own ++ Enum.map(deps, fn {module, beam, _dep} -> {module, beam} end)

    with {:ok, index} <- Tags.index(beams, app.tags_cache),
         [] <- no_docs(app, own, deps, MapSet.new(index.no_docs)),
         {:ok, tags} <- Join.tags(index, config_tags) do
      {:ok, tags, tag_problems(app, index.tags, own)}
    else
      {:error, message} -> {:error, [Messages.problem(message)]}
      messages -> {:error, messages}
    end
  end

  defp callee_modules(records) do
    for %{calls: calls} <- records, %{callee: callee} <- calls, uniq: true do
      elem(callee, 0)
    end
  end

  defp no_docs(app, own, deps, no_docs) do
    own = for {module, _beam} <- own, elixir?(module), do: module
    own_missing = Enum.filter(own, &(&1 in no_docs))
    siblings = App.siblings(app)

    sibling_messages =
      deps
      |> Enum.filter(fn {module, _beam, dep} ->
        dep in siblings and module in no_docs and elixir?(module)
      end)
      |> Enum.group_by(&elem(&1, 2), &elem(&1, 0))
      |> Enum.map(fn {dep, modules} -> Messages.no_docs(dep, modules) end)

    case own_missing do
      [] -> sibling_messages
      ^own -> [Messages.no_docs(app.name, :all) | sibling_messages]
      modules -> [Messages.no_docs(app.name, modules) | sibling_messages]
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
