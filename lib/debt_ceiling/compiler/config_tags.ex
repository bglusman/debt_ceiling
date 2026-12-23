defmodule DebtCeiling.Compiler.ConfigTags do
  @moduledoc false
  # The config's tags on a function that its module does not have: a typo, or a function that is gone. Such
  # a tag counts nothing, and nothing else would say so. The compiler warns about them, and the
  # `:debt_tags` source reports them.

  alias DebtCeiling.Compiler.App
  alias DebtCeiling.Tags.Tag

  @doc false
  # Those of `tags` whose module is compiled in the project, its dependencies, Elixir or Erlang, and
  # exports no such function or macro. `skip` are the names of apps whose modules may be out of date.
  @spec missing(App.t(), [Tag.t()], [String.t()]) :: [Tag.t()]
  def missing(%App{} = app, tags, skip \\ []) do
    tags = for %Tag{target: {_module, _name, _arity}} = tag <- tags, do: tag
    modules = tags |> Enum.map(&elem(&1.target, 0)) |> Enum.uniq()
    own = Map.new(App.modules(app))
    deps = App.dep_modules(app, modules -- Map.keys(own))
    skipped = for {module, _beam, dep} <- deps, dep in skip, do: module
    beams = deps |> Enum.reverse() |> Map.new(fn {module, beam, _dep} -> {module, beam} end)
    beams = Map.merge(beams, own)

    exports = exports_of(modules -- skipped, beams)

    for %{target: {module, name, arity}} = tag <- tags,
        exported = exports[module],
        not exported?(exported, Atom.to_string(name), arity),
        do: tag
  end

  @doc false
  # The functions of `unread` (modules of packages without docs, each with its package) that `tags` name
  # at some of the arities they are exported with, and the others: only docs would tell whether those are
  # the same function, with default arguments.
  @spec other_arities(App.t(), [Tag.t()], [{module(), String.t()}]) ::
          [{Tag.target(), [Tag.target(), ...], String.t()}]
  def other_arities(%App{} = app, tags, unread) do
    packages = Map.new(unread)
    tagged = for %Tag{target: {_, _, _} = target} <- tags, do: target
    whole = for %Tag{target: module} when is_atom(module) <- tags, do: module
    modules = for {module, _, _} <- tagged, is_map_key(packages, module), uniq: true, do: module
    deps = app |> App.dep_modules(modules) |> Enum.reverse()
    beams = Map.new(deps, fn {module, beam, _dep} -> {module, beam} end)
    exports = exports_of(modules -- whole, beams)

    for {module, name, arity} = target <- tagged,
        exported = exports[module],
        exported?(exported, Atom.to_string(name), arity),
        others =
          for(
            other <- 0..255,
            {module, name, other} not in tagged,
            exported?(exported, Atom.to_string(name), other),
            do: {module, name, other}
          ),
        others != [],
        do: {target, others, packages[module]}
  end

  defp exports_of(modules, beams) do
    for module <- modules,
        exports = exports(beams[module] || :code.which(module)),
        into: %{},
        do: {module, exports}
  end

  # Read from the file: loading a module can run its code.
  defp exports(beam) when is_binary(beam), do: exports(String.to_charlist(beam))

  defp exports([_ | _] = beam) do
    case :beam_lib.chunks(beam, [:exports]) do
      {:ok, {_module, [exports: exports]}} -> exports
      {:error, :beam_lib, _reason} -> nil
    end
  end

  # Not found, or in no file.
  defp exports(_which), do: nil

  defp exported?(exports, name, arity) do
    Enum.any?(exports, fn {exported, exported_arity} ->
      case Atom.to_string(exported) do
        ^name -> exported_arity == arity
        "MACRO-" <> ^name -> exported_arity == arity + 1
        _ -> false
      end
    end)
  end

  @doc false
  @spec text(Tag.t()) :: String.t()
  def text(%Tag{target: {module, name, arity}}) do
    "debt_tags: the tag on #{Exception.format_mfa(module, name, arity)} counts no calls, as the module has no " <>
      "such public function or macro"
  end
end
