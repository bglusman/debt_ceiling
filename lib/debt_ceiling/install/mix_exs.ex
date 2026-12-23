defmodule DebtCeiling.Install.MixExs do
  @moduledoc false
  # Reads and edits the source of a `mix.exs` for `mix debt_ceiling.install`.
  #
  # The file is parsed, never evaluated, and an edit is spliced into its text, so everything else in it
  # stays as it is written, comments included. A value that is not written out where it is used (a
  # function call, a merge) is never edited: `wire/2` then changes nothing and says what to add.

  alias DebtCeiling.Install.Source

  @package :debt_ceiling
  @tracer DebtCeiling.Tracer
  @default_envs [:dev, :test]

  @type dep :: %{source: String.t(), envs: [atom()]}

  @doc false
  # The directory of an umbrella's apps, when the file is an umbrella's; `:unknown` when it is not a
  # plain string.
  @spec apps_path(String.t()) :: {:ok, String.t()} | :none | :unknown
  def apps_path(text), do: string_option(text, :apps_path)

  @doc false
  # Whether the project is an app of an umbrella: its lockfile is in a directory above it.
  @spec umbrella_app?(String.t()) :: boolean()
  def umbrella_app?(text), do: match?({:ok, "../" <> _}, string_option(text, :lockfile))

  defp string_option(text, key) do
    with {:ok, source} <- Source.parse(text),
         {:ok, project} <- project(source) do
      case Source.fetch(project, key) do
        {:ok, {:__block__, _, [value]}} when is_binary(value) -> {:ok, value}
        :none -> :none
        _ -> :unknown
      end
    else
      _ -> :none
    end
  end

  @doc false
  # Whether the project compiles with docs, as `docs:` in its `elixirc_options:` says, or a function or
  # attribute these come from; `:computed` when it is there but not written out.
  @spec docs(String.t()) :: boolean() | :computed
  def docs(text) do
    with {:ok, source} <- Source.parse(text),
         {:ok, project} <- project(source),
         {:ok, options} <- Source.fetch(project, :elixirc_options) do
      cond do
        mentions?(
          source,
          options,
          &match?({{:__block__, _, [:docs]}, {:__block__, _, [false]}}, &1)
        ) ->
          false

        mentions?(source, options, &computed_docs?/1) ->
          :computed

        true ->
          true
      end
    else
      _ -> true
    end
  end

  defp computed_docs?({{:__block__, _, [:docs]}, value}),
    do: not match?({:__block__, _, [true]}, value)

  defp computed_docs?(_node), do: false

  @doc false
  # The project's dependency on this package: its source, and the environments it is installed in.
  # With `up: n`, a relative `path:` is rewritten for a `mix.exs` that many directories further down.
  @spec dep(String.t(), up: non_neg_integer()) :: {:ok, dep()} | :none
  def dep(text, opts \\ []) do
    with {:ok, source} <- Source.parse(text),
         {:ok, project} <- project(source),
         {:ok, deps} <- deps_list(source, project),
         node when node != nil <- Enum.find(Source.items(deps), &package?/1) do
      options = options(node)
      dep = Source.slice(source, node)
      {:ok, %{source: deeper(dep, options[:path], opts[:up] || 0), envs: envs(options[:only])}}
    else
      _ -> :none
    end
  end

  defp package?({:__block__, _, [{name, _}]}), do: atom?(name, @package)
  defp package?({:{}, _, [name | _]}), do: atom?(name, @package)
  defp package?(_node), do: false

  defp atom?({:__block__, _, [value]}, atom), do: value == atom
  defp atom?(_node, _atom), do: false

  # The options written as plain keys, as `[{key, value node}]`.
  defp options({:__block__, _, [{_name, options}]}), do: pairs(options)
  defp options({:{}, _, parts}), do: pairs(List.last(parts))

  defp pairs({:__block__, _, [list]}) when is_list(list), do: pairs(list)
  defp pairs(list) when is_list(list), do: for({{:__block__, _, [k]}, v} <- list, do: {k, v})
  defp pairs(_node), do: []

  defp deeper(dep, {:__block__, _, [path]}, up) when is_binary(path) and up > 0 do
    if Path.type(path) == :relative,
      do: String.replace(dep, inspect(path), inspect(String.duplicate("../", up) <> path)),
      else: dep
  end

  defp deeper(dep, _path, _up), do: dep

  defp envs({:__block__, _, [env]}) when is_atom(env) and env != nil, do: [env]

  defp envs({:__block__, _, [[_ | _] = envs]}) do
    if Enum.all?(envs, &match?({:__block__, _, [env]} when is_atom(env), &1)),
      do: for({:__block__, _, [env]} <- envs, do: env),
      else: @default_envs
  end

  defp envs(_only), do: @default_envs

  @doc false
  # Adds the compiler and the tracer to a `mix.exs`, in the environments `envs:`, keeping what is there,
  # and the dependency `dep:` (source) when it is given and missing. Returns:
  #
  #   * `{:ok, text}` - the new text, or the same one when it has everything;
  #   * `{:manual, snippet}` - a part cannot be edited safely, so nothing was: what to add.
  @spec wire(String.t(), envs: [atom()], dep: String.t() | nil) ::
          {:ok, String.t()} | {:manual, String.t()}
  def wire(text, opts) do
    envs = Keyword.fetch!(opts, :envs)
    parts = [dep: opts[:dep], compilers: envs, tracers: envs]

    Enum.reduce_while(parts, {:ok, text}, fn {part, value}, {:ok, text} ->
      case edit(part, value, text) do
        {:ok, text} -> {:cont, {:ok, text}}
        other -> {:halt, other}
      end
    end)
    |> case do
      :manual -> {:manual, snippet(opts[:dep], envs)}
      result -> result
    end
  end

  defp edit(:dep, nil, text), do: {:ok, text}

  defp edit(part, value, text) do
    with {:ok, source} <- Source.parse(text),
         {:ok, project} <- project(source),
         {:ok, new} <- edit(part, value, source, project),
         # The edits are to text: one that broke the file is not written.
         {:ok, _} <- Source.parse(new) do
      {:ok, new}
    else
      _ -> :manual
    end
  end

  defp edit(:dep, dep, source, project) do
    case {dep(source.text), Source.fetch(project, :deps)} do
      {{:ok, _}, _} -> {:ok, source.text}
      {:none, :none} -> {:ok, Source.append(source, project, "deps: [#{dep}]")}
      {:none, _} -> add_dep(source, deps_list(source, project), dep)
    end
  end

  defp edit(:compilers, envs, source, project) do
    ours = guarded(envs, ":#{@package}")

    case Source.fetch(project, :compilers) do
      :none -> {:ok, Source.append(source, project, "compilers: Mix.compilers() ++ #{ours}")}
      {:ok, _} -> concat(source, project, :compilers, ours, &lists?(&1, @package))
      :unknown -> :manual
    end
  end

  defp edit(:tracers, envs, source, project) do
    ours = guarded(envs, inspect(@tracer))

    case Source.fetch(project, :elixirc_options) do
      :none ->
        {:ok, Source.append(source, project, "elixirc_options: [tracers: #{ours}]")}

      {:ok, options} ->
        if Source.items(options),
          do: tracers(source, options, ours),
          else: called(source, options)

      :unknown ->
        :manual
    end
  end

  defp add_dep(source, {:ok, deps}, dep), do: {:ok, Source.append(source, deps, dep)}
  defp add_dep(_source, :error, _dep), do: :manual

  defp tracers(source, options, ours) do
    case Source.fetch(options, :tracers) do
      :none -> {:ok, Source.append(source, options, "tracers: #{ours}")}
      {:ok, _} -> concat(source, options, :tracers, ours, &alias?(&1, @tracer))
      :unknown -> :manual
    end
  end

  # Options from a function or an attribute: nothing to do when the tracer is there already.
  defp called(source, options) do
    if mentions?(source, options, &alias?(&1, @tracer)), do: {:ok, source.text}, else: :manual
  end

  # `value ++ ours`: whatever makes the list, it stays as it is. A literal that is no list is a mistake,
  # not ours to build on.
  defp concat(source, keyword, key, ours, ours?) do
    {:ok, value} = Source.fetch(keyword, key)

    cond do
      mentions?(source, value, ours?) -> {:ok, source.text}
      match?({:__block__, _, [literal]} when not is_list(literal), value) -> :manual
      true -> Source.concat(source, keyword, key, ours)
    end
  end

  defp guarded(envs, entry), do: "if(Mix.env() in #{inspect(envs)}, do: [#{entry}], else: [])"

  defp lists?({:__block__, _, [list]}, atom) when is_list(list),
    do: Enum.any?(list, &atom?(&1, atom))

  defp lists?(_node, _atom), do: false

  defp alias?({:__aliases__, _, [_ | _] = parts}, module),
    do: Enum.all?(parts, &is_atom/1) and Module.concat(parts) == module

  defp alias?(_node, _module), do: false

  # Whether `found?` is true of a node of `value`, or of the functions and attributes of the project it
  # uses, and those they use.
  defp mentions?(source, value, found?), do: search([value], source, found?, MapSet.new())

  defp search([], _source, _found?, _seen), do: false

  defp search([node | rest], source, found?, seen) do
    nodes = node |> Macro.prewalker() |> Enum.to_list()
    names = for {name, _, _} <- nodes, is_atom(name), name not in seen, uniq: true, do: name

    Enum.any?(nodes, found?) or
      search(definitions(source, names) ++ rest, source, found?, Enum.into(names, seen))
  end

  defp definitions(source, names) do
    for node <- project_module(source),
        name = defined(node),
        name in names,
        do: node
  end

  defp defined({kind, _, [{:when, _, [{name, _, _} | _]} | _]}) when kind in [:def, :defp],
    do: name

  defp defined({kind, _, [{name, _, _} | _]}) when kind in [:def, :defp], do: name
  defp defined({:@, _, [{name, _, [_]}]}), do: name
  defp defined(_node), do: nil

  # What to add by hand.
  defp snippet(dep, envs) do
    project = """
    # in project/0
    compilers: Mix.compilers() ++ #{guarded(envs, ":#{@package}")},
    elixirc_options: [
      tracers: #{guarded(envs, inspect(@tracer))}
    ]
    """

    dep = if dep, do: ["\n# in deps/0\n", Code.format_string!(dep), "\n"], else: ""
    String.replace(project <> IO.iodata_to_binary(dep), ~r/^(?=.)/m, "    ")
  end

  # The list `project/0` returns. It is `:error` when it is not written out there.
  defp project(source), do: returned_list(source, :project)

  defp deps_list(source, project) do
    case Source.fetch(project, :deps) do
      {:ok, {name, _, args}} when is_atom(name) and args in [nil, []] ->
        returned_list(source, name)

      {:ok, node} ->
        if Source.items(node), do: {:ok, node}, else: :error

      _ ->
        :error
    end
  end

  # The list literal a function without arguments ends in.
  defp returned_list(source, name) do
    bodies =
      for {kind, _, [{^name, _, args}, body]} <- project_module(source),
          kind in [:def, :defp],
          args in [nil, []],
          {{:__block__, _, [:do]}, body} <- body,
          do: last(body)

    case bodies do
      [body] -> if Source.items(body), do: {:ok, body}, else: :error
      _ -> :error
    end
  end

  defp last({:__block__, _, [_, _ | _] = expressions}), do: List.last(expressions)
  defp last(expression), do: expression

  # The expressions in the body of the module that uses `Mix.Project`.
  defp project_module(source) do
    modules =
      for {:defmodule, _, [_name, [{{:__block__, _, [:do]}, body} | _]]} <- block(source.ast),
          do: block(body)

    Enum.find(modules, [], fn body ->
      Enum.any?(body, &match?({:use, _, [{:__aliases__, _, [:Mix, :Project]} | _]}, &1))
    end)
  end

  defp block({:__block__, _, [literal]}) when is_list(literal), do: []
  defp block({:__block__, _, expressions}), do: expressions
  defp block(expression), do: [expression]
end
