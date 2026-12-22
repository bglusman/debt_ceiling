defmodule DebtCeiling.AST.Scope do
  @moduledoc false
  # Walks a file's AST while tracking the lexical environment of each node.
  #
  # The environment given with each node has:
  #
  #   * `module` - the enclosing module, with nested `defmodule` names joined (`Outer.Inner`), or `nil`.
  #     `defprotocol` is a module like `defmodule`; `defimpl P, for: M` is `P.M` (`P.Outer` without
  #     `for:` inside `Outer`, and `P` for a list of modules)
  #   * `aliases` - a map from the short alias atom (`Inner`) to the module it names
  #   * `imports` - a list of `{module, filter}`, newest first, where `filter` is `:all`,
  #     `{:only, [{name, arity}]}` or `{:except, [{name, arity}]}`; `Kernel` is imported to begin with
  #   * `scope` - `{module, function, arity}` inside a definition (`def`, `defp`, `defmacro`,
  #     `defmacrop`, `defdelegate`, `defguard`, `defguardp`; default arguments counted in the arity),
  #     `{module, :body}` elsewhere in a module, `nil` outside any module
  #
  # `alias`, `import` and `require` take effect for the expressions after them in the same block and
  # for anything nested inside those; a nested module's or a function's own directives do not leak out.
  # A nested `defmodule Inner` also aliases `Inner` in the enclosing module, as Elixir does.
  # The walk does not descend into the arguments of `alias` (names, not code) or into a `defmodule`'s
  # name. A definition's head (`f(x)` in `def f(x)`, with or without `when`) is not given to `fun`, since
  # it defines rather than calls `f`; its arguments (defaults included) and guards are.

  @type filter :: :all | {:only, [{atom(), arity()}]} | {:except, [{atom(), arity()}]}
  @type env :: %{
          module: module() | nil,
          aliases: %{atom() => module()},
          imports: [{module(), filter()}],
          scope: DebtCeiling.Finding.scope()
        }

  @defs [:def, :defp, :defmacro, :defmacrop, :defdelegate, :defguard, :defguardp]

  @doc """
  Prewalks `quoted`, calling `fun.(node, env, acc)` on every node and returning the final `acc`.
  """
  @spec walk(Macro.t(), acc, (Macro.t(), env(), acc -> acc)) :: acc when acc: term()
  def walk(quoted, acc, fun) do
    env = %{module: nil, aliases: %{}, imports: [{Kernel, :all}], scope: nil}
    {_env, acc} = visit(quoted, env, acc, fun)
    acc
  end

  @doc """
  The module that `ast` names in `env`: an alias (expanded with the current aliases), `__MODULE__` or
  an atom. `nil` when it names no module known without running code (a variable, `unquote/1`).
  """
  @spec expand(Macro.t(), env()) :: module() | nil
  def expand({:__aliases__, _, [:"Elixir" | rest]}, _env) when rest != [],
    do: Module.concat(rest)

  def expand({:__aliases__, _, [head | rest]}, env) when is_atom(head) do
    case Map.fetch(env.aliases, Module.concat([head])) do
      {:ok, full} when rest == [] -> full
      {:ok, full} -> Module.concat([full | rest])
      :error -> Module.concat([head | rest])
    end
  end

  def expand({:__aliases__, _, [{:__MODULE__, _, ctx} | rest]}, %{module: mod})
      when is_atom(ctx) and mod != nil,
      do: Module.concat([mod | rest])

  def expand({:__MODULE__, _, ctx}, %{module: mod}) when is_atom(ctx), do: mod
  def expand(atom, _env) when is_atom(atom) and atom not in [nil, true, false], do: atom
  def expand(_ast, _env), do: nil

  # Returns {env after the node, acc}; only blocks and directives change the env they return.
  defp visit({:__block__, _, exprs} = node, env, acc, fun) when is_list(exprs) do
    acc = fun.(node, env, acc)

    Enum.reduce(exprs, {env, acc}, fn expr, {env, acc} -> visit(expr, env, acc, fun) end)
  end

  defp visit({kind, _, [name, [{:do, body}]]} = node, env, acc, fun)
       when kind in [:defmodule, :defprotocol] do
    acc = fun.(node, env, acc)
    {module, env} = define_module(name, env)

    {_inner, acc} =
      if module,
        do: visit(body, %{env | module: module, scope: {module, :body}}, acc, fun),
        else: visit(body, env, acc, fun)

    {env, acc}
  end

  defp visit({:defimpl, _, [protocol | rest]} = node, env, acc, fun) do
    case impl_parts(rest) do
      {:ok, opts, body} ->
        acc = fun.(node, env, acc)
        # The protocol and the `for:` modules are references, visited in the enclosing env.
        {_env, acc} = visit_all([protocol | Keyword.values(opts)], env, acc, fun)

        {_inner, acc} =
          case impl_module(protocol, opts, env) do
            nil -> visit(body, env, acc, fun)
            module -> visit(body, %{env | module: module, scope: {module, :body}}, acc, fun)
          end

        {env, acc}

      :error ->
        visit_node(node, env, acc, fun)
    end
  end

  defp visit({kind, _, [head | rest]} = node, env, acc, fun) when kind in @defs do
    acc = fun.(node, env, acc)
    inner = %{env | scope: def_scope(head, env)}
    {_inner, acc} = visit_head(head, inner, acc, fun)
    {_inner, acc} = visit_all(rest, inner, acc, fun)
    {env, acc}
  end

  defp visit({:alias, _, [target | opts]} = node, env, acc, fun),
    do: {add_alias(target, opts, env), fun.(node, env, acc)}

  defp visit({directive, _, [target | opts]} = node, env, acc, fun)
       when directive in [:import, :require] do
    acc = fun.(node, env, acc)
    {_env, acc} = visit_all([target | opts], env, acc, fun)

    case directive do
      :import -> {add_import(target, opts, env), acc}
      :require -> {add_require(target, opts, env), acc}
    end
  end

  defp visit({_form, _, _args} = node, env, acc, fun), do: visit_node(node, env, acc, fun)

  defp visit({left, right} = node, env, acc, fun) do
    acc = fun.(node, env, acc)
    {_env, acc} = visit_all([left, right], env, acc, fun)
    {env, acc}
  end

  defp visit(list, env, acc, fun) when is_list(list) do
    acc = fun.(list, env, acc)
    {_env, acc} = visit_all(list, env, acc, fun)
    {env, acc}
  end

  defp visit(literal, env, acc, fun), do: {env, fun.(literal, env, acc)}

  defp visit_node({form, _, args} = node, env, acc, fun) do
    acc = fun.(node, env, acc)
    {_env, acc} = if is_atom(form), do: {env, acc}, else: visit(form, env, acc, fun)
    {_env, acc} = if is_list(args), do: visit_all(args, env, acc, fun), else: {env, acc}
    {env, acc}
  end

  # `defimpl P, for: M do ... end` (and `defimpl P do ... end`, or `do:` among the options): the
  # options without `:do`, and the body.
  defp impl_parts(rest) do
    if rest != [] and Enum.all?(rest, &(is_list(&1) and Keyword.keyword?(&1))) do
      case Keyword.pop(Enum.concat(rest), :do) do
        {nil, _opts} -> :error
        {body, opts} -> {:ok, opts, body}
      end
    else
      :error
    end
  end

  # Mirrors Kernel.defimpl/3: the protocol joined with the `for:` module (the enclosing module without
  # one). A list of modules, or a module not known without running code, gives the protocol's name.
  defp impl_module(protocol, opts, env) do
    case expand(protocol, env) do
      nil ->
        nil

      proto ->
        target =
          case Keyword.fetch(opts, :for) do
            {:ok, list} when is_list(list) -> nil
            {:ok, target} -> expand(target, env)
            :error -> env.module
          end

        if target, do: Module.concat(proto, target), else: proto
    end
  end

  defp visit_all(nodes, env, acc, fun) do
    acc = Enum.reduce(nodes, acc, fn node, acc -> elem(visit(node, env, acc, fun), 1) end)
    {env, acc}
  end

  defp visit_head({:when, _, [head | guards]}, env, acc, fun) do
    {_env, acc} = visit_head(head, env, acc, fun)
    visit_all(guards, env, acc, fun)
  end

  defp visit_head({name, _, args}, env, acc, fun) when is_atom(name),
    do: if(is_list(args), do: visit_all(args, env, acc, fun), else: {env, acc})

  defp visit_head(head, env, acc, fun), do: visit(head, env, acc, fun)

  # Mirrors Kernel.defmodule/2: a nested `defmodule A.B` defines `Outer.A.B` and aliases `A`.
  defp define_module({:__aliases__, _, [head | rest]}, %{module: outer} = env)
       when is_atom(head) and head != :"Elixir" and outer != nil do
    short = Module.concat([head])
    aliased = Module.concat(outer, short)
    {Module.concat([aliased | rest]), put_alias(env, short, aliased)}
  end

  defp define_module(name, env), do: {expand(name, env), env}

  defp def_scope(head, env) do
    case {env.module, call_head(head)} do
      {nil, _} -> env.scope
      {_, nil} -> env.scope
      {mod, {name, arity}} -> {mod, name, arity}
    end
  end

  defp call_head({:when, _, [head | _]}), do: call_head(head)
  defp call_head({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp call_head({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0}
  defp call_head(_), do: nil

  defp add_alias({{:., _, [base, :{}]}, _, children}, _opts, env) do
    case expand(base, env) do
      nil -> env
      base -> Enum.reduce(children, env, &add_child_alias(&1, base, &2))
    end
  end

  defp add_alias(target, opts, env) do
    with full when full != nil <- expand(target, env),
         short when short != nil <- alias_name(full, opts) do
      put_alias(env, short, full)
    else
      _ -> env
    end
  end

  defp add_child_alias({:__aliases__, _, [_ | _] = parts}, base, env) do
    if Enum.all?(parts, &is_atom/1),
      do: put_alias(env, Module.concat([List.last(parts)]), Module.concat([base | parts])),
      else: env
  end

  defp add_child_alias(_child, _base, env), do: env

  defp alias_name(full, [opts]) when is_list(opts) do
    case Keyword.get(opts, :as) do
      {:__aliases__, _, [short]} when is_atom(short) -> Module.concat([short])
      nil -> alias_name(full, [])
      _other -> nil
    end
  end

  # An Erlang module has no short name to alias without `as:`.
  defp alias_name(full, _opts) do
    case Atom.to_string(full) do
      "Elixir." <> name -> name |> String.split(".") |> List.last() |> then(&Module.concat([&1]))
      _erlang -> nil
    end
  end

  # `require M` aliases nothing; `require M, as: A` aliases `A`.
  defp add_require(target, [opts], env) when is_list(opts) do
    if Keyword.has_key?(opts, :as), do: add_alias(target, [opts], env), else: env
  end

  defp add_require(_target, _opts, env), do: env

  defp put_alias(env, short, full), do: %{env | aliases: Map.put(env.aliases, short, full)}

  defp add_import(target, opts, env) do
    case expand(target, env) do
      nil ->
        env

      mod ->
        imports = Enum.reject(env.imports, &(elem(&1, 0) == mod))
        %{env | imports: [{mod, import_filter(opts)} | imports]}
    end
  end

  defp import_filter([opts]) when is_list(opts) do
    cond do
      is_list(opts[:only]) -> {:only, arities(opts[:only])}
      is_list(opts[:except]) -> {:except, arities(opts[:except])}
      true -> :all
    end
  end

  defp import_filter(_opts), do: :all

  defp arities(list), do: for({name, arity} when is_atom(name) <- list, do: {name, arity})
end
