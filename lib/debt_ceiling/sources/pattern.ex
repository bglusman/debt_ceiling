defmodule DebtCeiling.Sources.Pattern do
  @moduledoc """
  Counts occurrences of a declared pattern in Elixir source, on the AST only (no compilation).

  Pattern forms (`pattern:`):

    * `{:call, Module, :fun | [:fun] | :any}` and `{:call, Module, :fun | [:fun] | :any, arity}` - a
      remote call after alias expansion, a piped call (the piped value counts in the arity, with or
      without parentheses) or a capture (`&Module.fun/2`). It also counts the calls that go round a
      rule: `apply(Module, :fun, [a, b])` (also `Kernel.apply/3`, `:erlang.apply/3` and a pipe into
      it), `Function.capture(Module, :fun, 2)` and `defdelegate fun(a, b), to: Module` (`as:` names
      the function it delegates to). The module and function must be atoms after expansion (an
      alias, `__MODULE__`, an atom) and the arguments a list of known length (the elements may be
      anything), or the arity an integer, as for debt tags: `apply(mod, :f, args)` and
      `apply(Mod, :f, [a | rest])` are not seen. Unlike debt tags, a pattern rule counts them in
      module-body code too, and in a module that is the callee itself. A `defdelegate` counts as a
      call from the function it defines, with a default argument giving it each arity. An unqualified call counts when `Module` is imported and the import's
      `only:`/`except:` allow that name and arity. The AST alone does not say what a module exports,
      so with `:any` an unqualified call counts only when `only:` names it. Calls inside typespecs do
      not count.
    * `{:module, Module}` - each reference to the module (aliases expanded), including `import`, `use`,
      typespecs, remote calls and captures, but not the `alias` line itself or a module's own name.
      An Elixir module written as an atom counts too (`apply(:"Elixir.My.Mod", :go, [])`); an Erlang
      module's name is an ordinary atom (`store: :ets`), so it counts only in remote calls and
      captures (`:ets.new(t, o)`, `&:ets.insert/2`). A module held in a variable
      (`apply(mod, :go, [])`) cannot be seen without running the code.
    * `{:struct, Module}` - `%Module{}` construction, match or update. Structs inside typespecs do
      not count: a type is not a runtime use.
    * `{:attribute, :name}` - each `@name`, set or read.
    * `{:match, quoted}` - a structural match of the quoted pattern: metadata is ignored, `_` and any
      variable match any subtree, and aliases in the source are expanded while aliases in the pattern
      are taken as written (full names); a remote call's module in the pattern, Elixir or Erlang,
      matches an alias of it in the source. Pipes are read as calls on both sides, so
      `quote(do: Process.put(_, _))` matches `:k |> Process.put(:v)`. Each variable matches any
      subtree on its own (`f(x, x)` does not need equal arguments, and `^x` matches any pin). A map
      matches as in Elixir: `%{}` matches any map and `%{a: _}` any map with the key `a`, extra keys
      allowed (a struct is `%Mod{}`, matching any struct of the module). A list is matched whole,
      but a last `...` stands for the rest of it, none included (`Repo.query(...)`, `f("q", ...)`).
      `x.y` and `x.y()` are one node. `__MODULE__` matches `__MODULE__` and an alias that expands to
      the enclosing module (`__MODULE__.Sub` is that module's child likewise); `__ENV__`, `__DIR__`,
      `__CALLER__` and `__STACKTRACE__` match themselves only.

  `pattern:` is one of these, or a non-empty list of them: a node that several match is one finding
  (of the most that any of them counts there), and its message, unless the rule gives one, names the
  patterns that matched it.

  `except:` is a pattern or a list of them too, and a node that one matches is not counted, nor is
  anything inside it: `use Boundary, deps: [M]` excepted leaves the `M` in `deps:` uncounted too. A
  node that merely encloses an excepted one is still counted. An `except:` is read as the counted
  patterns are, so it needs the same care with piped calls and typespecs.

  `allowed_in:` lists files (exact paths or globs) where nothing is counted. `exempt_marker:` is a
  comment text: a comment containing it after code on a line exempts that line only; a comment
  containing it alone on its line exempts the next line. Only `.ex` and `.exs` files are read.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Files, Finding}
  alias DebtCeiling.AST.Scope
  alias DebtCeiling.Sources.OptionChecks
  alias DebtCeiling.Sources.Pattern.Options

  @typespecs [:spec, :type, :typep, :opaque, :callback, :macrocallback]
  @special_forms Kernel.SpecialForms.__info__(:macros) |> Keyword.keys() |> Enum.uniq()
  @own_names [:__ENV__, :__DIR__, :__CALLER__, :__STACKTRACE__]
  @id :__debt_ceiling_id__

  @impl true
  def id, do: :pattern

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def option_keys, do: [:pattern, :except, :allowed_in, :exempt_marker]

  # Every match is debt, never a verdict on its own, so there is no signal policy.
  @impl true
  def policies, do: [:ceiling, :ledger]

  @impl true
  defdelegate validate_opts(opts), to: Options, as: :validate

  @impl true
  def explain(opts) do
    exempt =
      case opts[:exempt_marker] do
        nil ->
          "nothing (no exempt_marker)"

        marker ->
          "a line whose trailing comment contains #{inspect(marker)}, or the line after a " <>
            "comment line that contains it."
      end

    Enum.join(
      [
        "Counts each #{Options.describe(opts[:pattern])} in .ex and .exs files, read as Elixir " <>
          "AST (aliases and imports resolved; nothing is compiled)."
      ] ++
        except_lines(opts[:except]) ++
        [
          "Not counted in: #{OptionChecks.describe_allowed_in(opts)}",
          "Exempt: #{exempt}"
        ],
      "\n"
    )
  end

  defp except_lines(nil), do: []

  defp except_lines(except),
    do: ["Not counted: each #{Options.describe(except)}, or anything inside one."]

  @impl true
  def findings(%Context{} = ctx, opts) do
    with {:ok, opts} <- validate_opts(opts) do
      allowed? = Files.glob_matcher(Keyword.get(opts, :allowed_in, []))
      patterns = patterns(opts[:pattern])
      excepts = patterns(Keyword.get(opts, :except, []))

      run = %{
        rule: ctx.rule.name,
        patterns: for(p <- patterns, do: {prepare_pattern(p), Options.describe(p)}),
        excepts: Enum.map(excepts, &prepare_pattern/1),
        steps: steps(patterns ++ excepts),
        marker: opts[:exempt_marker],
        message: opts[:message]
      }

      ctx.files
      |> Enum.filter(&(Path.extname(&1) in [".ex", ".exs"] and not allowed?.(&1)))
      |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
        case file_findings(ctx.root, file, run) do
          {:ok, found} -> {:cont, {:ok, [found | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, per_file} ->
          {:ok, per_file |> Enum.reverse() |> Enum.concat()}

        error ->
          error
      end
    end
  end

  # A pattern, or a list of them.
  defp patterns(patterns) when is_list(patterns), do: patterns
  defp patterns(pattern), do: [pattern]

  defp file_findings(root, file, run) do
    with {:ok, source} <- read(root, file),
         {:ok, ast, comments} <- parse(source, file) do
      exempt = exempt_lines(comments, run.marker)

      {found, excepted} =
        ast
        |> prepare(run.steps)
        |> tag_nodes(run.excepts != [])
        |> Scope.walk({[], []}, fn node, env, {found, excepted} ->
          {count(run, node, env, found), except(run, node, env, excepted)}
        end)

      inside = inside_ids(excepted)

      found
      |> Enum.reverse()
      |> Enum.reject(fn {id, line, _scope, _n, _text} -> id in inside or line in exempt end)
      |> Enum.flat_map(fn {_id, line, scope, n, text} ->
        finding =
          Finding.new(
            rule: run.rule,
            kind: :pattern,
            file: file,
            line: line,
            scope: scope,
            message: run.message || text
          )

        List.duplicate(finding, n)
      end)
      |> then(&{:ok, &1})
    end
  end

  # A node that several patterns match is one finding: of the most that any of them counts there, and
  # named by those that match.
  defp count(run, node, env, found) do
    case for(
           {pattern, text} <- run.patterns,
           n = occurrences(pattern, node, env),
           n > 0,
           do: {n, text}
         ) do
      [] ->
        found

      matched ->
        {ns, texts} = Enum.unzip(matched)
        text = texts |> Enum.uniq() |> Enum.join(" and ")
        [{id(node), line(node), scope(node, env), Enum.max(ns), text} | found]
    end
  end

  defp except(%{excepts: []}, _node, _env, excepted), do: excepted

  defp except(run, node, env, excepted) do
    if Enum.any?(run.excepts, &(occurrences(&1, node, env) > 0)),
      do: [node | excepted],
      else: excepted
  end

  # The ids of an excepted node and of everything inside it.
  defp inside_ids(excepted) do
    Enum.reduce(excepted, MapSet.new(), fn node, ids ->
      {_node, ids} =
        Macro.prewalk(node, ids, fn
          {_form, meta, _args} = inner, ids when is_list(meta) ->
            {inner, MapSet.put(ids, meta[@id])}

          inner, ids ->
            {inner, ids}
        end)

      ids
    end)
  end

  # Numbers the nodes, so that what is inside an excepted node can be told from what is not.
  defp tag_nodes(ast, false), do: ast

  defp tag_nodes(ast, true) do
    {ast, _count} =
      Macro.prewalk(ast, 0, fn
        {form, meta, args}, n when is_list(meta) -> {{form, [{@id, n} | meta], args}, n + 1}
        node, n -> {node, n}
      end)

    ast
  end

  # A `defdelegate` is a call from the function it defines.
  defp scope({:defdelegate, _, [head | _]}, %{module: module} = env) when module != nil do
    case head_arities(head) do
      {name, arities} -> {module, name, List.last(arities)}
      nil -> env.scope
    end
  end

  defp scope(_node, env), do: env.scope

  defp id({_form, meta, _args}) when is_list(meta), do: meta[@id]
  defp id(_node), do: nil

  defp read(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, source} ->
        if String.valid?(source), do: {:ok, source}, else: {:error, "#{file}: not valid UTF-8"}

      {:error, reason} ->
        {:error, "#{file}: cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp parse(source, file) do
    case Code.string_to_quoted_with_comments(source, file: file, emit_warnings: false) do
      {:ok, ast, comments} ->
        {:ok, ast, comments}

      {:error, {location, message, token}} ->
        {:error, "#{file}:#{error_line(location)}: #{error_message(message, token)}"}
    end
  end

  # A mismatched delimiter reports the opening line as `line` and the bad token's as `end_line`.
  defp error_line(location) when is_list(location),
    do: Keyword.get(location, :end_line) || Keyword.get(location, :line)

  defp error_line(line), do: line

  defp error_message({prefix, suffix}, token), do: String.trim(prefix <> token <> suffix)
  defp error_message(message, token), do: String.trim(message <> token)

  defp exempt_lines(_comments, nil), do: MapSet.new()

  # A trailing comment (code before it on its line) has previous_eol_count 0.
  defp exempt_lines(comments, marker) do
    for %{line: line, text: text} = comment <- comments,
        String.contains?(text, marker),
        exempt <- if(comment.previous_eol_count == 0, do: [line], else: [line, line + 1]),
        into: MapSet.new(),
        do: exempt
  end

  defp line({_form, meta, _args}) when is_list(meta), do: meta[:line]
  defp line(_node), do: nil

  # What the tree is prepared for, from the patterns that will read it. A pipe becomes an ordinary call
  # (`x |> f` and `x |> f()` are `f(x)`) for call and match patterns, and a pattern written with a pipe is
  # read the same way. Typespecs (`String.t()` in a spec is not a call, nor `%M{}` in a type a use) and
  # the `/` of a capture are marked, for call and struct patterns to leave out; a capture's call carries
  # its arity. Nothing is removed from the tree, so a module or a match pattern still sees all of it.
  defp steps(patterns) do
    kinds = Enum.map(patterns, &elem(&1, 0))

    [
      {:unpipe, Enum.any?(kinds, &(&1 in [:call, :match]))},
      {:typespec, Enum.any?(kinds, &(&1 in [:call, :struct]))},
      {:capture, :call in kinds}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp prepare(ast, []), do: ast

  defp prepare(ast, steps) do
    Macro.prewalk(ast, fn node -> Enum.reduce(steps, node, &step/2) end)
  end

  defp step(:unpipe, node), do: unpipe(node)
  defp step(:typespec, node), do: mark_typespec(node)
  defp step(:capture, node), do: capture(node)

  # A match pattern written with a pipe matches the same calls as one written without.
  defp prepare_pattern({:match, quoted}), do: {:match, Macro.prewalk(quoted, &unpipe/1)}
  defp prepare_pattern(pattern), do: pattern

  defp mark_typespec({:@, meta, [{kind, kind_meta, args}]})
       when kind in @typespecs and is_list(args),
       do: {:@, meta, [{kind, kind_meta, Macro.prewalk(args, &not_runtime/1)}]}

  defp mark_typespec(node), do: node

  defp not_runtime({form, meta, args}) when is_list(meta),
    do: {form, [{:not_runtime, true} | meta], args}

  defp not_runtime(node), do: node

  defp unpipe({:|>, _, [left, {call, meta, args}]}) when is_list(args) and call != :__aliases__,
    do: {call, meta, [left | args]}

  # `x |> f` without parentheses: `f` is a call, not a variable.
  defp unpipe({:|>, _, [left, {call, meta, ctx}]})
       when is_atom(call) and is_atom(ctx) and call != :__aliases__,
       do: {call, meta, [left]}

  defp unpipe(node), do: node

  defp capture({:&, m, [{:/, slash_meta, [{call, meta, args}, arity]}]})
       when is_integer(arity) and (args == [] or is_atom(args)),
       do:
         {:&, m,
          [
            {:/, [{:not_runtime, true} | slash_meta],
             [{call, [capture_arity: arity] ++ meta, []}, arity]}
          ]}

  defp capture(node), do: node

  # How many findings `node` is. A module pattern also counts a remote call on the module written
  # as an atom (`:ets.new(t, o)`, `&:ets.insert/2`) and, for an Elixir module, its atom among a
  # node's arguments (`apply(:"Elixir.My.Mod", :go, [])`), at that node's line. An Erlang module's
  # name is an ordinary atom (`store: :ets`), so only its remote calls count.
  defp occurrences(pattern, node, env) do
    if elem(pattern, 0) in [:call, :struct] and not_runtime?(node),
      do: 0,
      else: occurrences_of(pattern, node, env)
  end

  # In a typespec, or the `/` of a capture.
  defp not_runtime?({_form, meta, _args}) when is_list(meta), do: meta[:not_runtime] == true
  defp not_runtime?(_node), do: false

  defp occurrences_of({:module, mod} = pattern, node, env) do
    bare = if elixir_module?(mod), do: bare_atoms(mod, node), else: call_target(mod, node)
    if(matches?(pattern, node, env), do: 1, else: 0) + bare
  end

  defp occurrences_of(pattern, node, env), do: if(matches?(pattern, node, env), do: 1, else: 0)

  defp elixir_module?(mod), do: String.starts_with?(Atom.to_string(mod), "Elixir.")

  # A remote call counts its target, not the function name.
  defp call_target(mod, {:., _, [target, fun]}) when is_atom(fun), do: atoms_in(mod, target)
  defp call_target(_mod, _node), do: 0

  # The `alias` line is not a use, nor a module's own name; an alias's parts are not atoms of their
  # own.
  defp bare_atoms(_mod, {:alias, _, _}), do: 0
  defp bare_atoms(_mod, {:__aliases__, _, _}), do: 0

  defp bare_atoms(mod, {kind, _, [_name | rest]}) when kind in [:defmodule, :defprotocol],
    do: atoms_in(mod, rest)

  defp bare_atoms(mod, {:., _, _} = node), do: call_target(mod, node)

  defp bare_atoms(mod, {_form, meta, args}) when is_list(meta) and is_list(args),
    do: atoms_in(mod, args)

  defp bare_atoms(_mod, _node), do: 0

  # Through lists and two-element tuples (keyword pairs), not into nodes: each is visited itself.
  defp atoms_in(mod, atom) when atom === mod, do: 1
  defp atoms_in(mod, list) when is_list(list), do: Enum.reduce(list, 0, &(atoms_in(mod, &1) + &2))
  defp atoms_in(mod, {left, right}), do: atoms_in(mod, left) + atoms_in(mod, right)
  defp atoms_in(_mod, _other), do: 0

  defp matches?({:call, mod, names}, node, env), do: matches?({:call, mod, names, nil}, node, env)

  defp matches?({:call, _mod, _names, _arity} = pattern, node, env),
    do: direct_call?(pattern, node, env) or indirect_call?(pattern, node, env)

  defp matches?({:module, mod}, {:__aliases__, _, _} = node, env),
    do: Scope.expand(node, env) == mod

  defp matches?({:struct, mod}, {:%, _, [name, {:%{}, _, _}]}, env),
    do: Scope.expand(name, env) == mod

  defp matches?({:attribute, name}, {:@, _, [{name, _, _}]}, _env), do: true
  defp matches?({:match, pattern}, node, env), do: same?(pattern, node, env)
  defp matches?(_pattern, _node, _env), do: false

  defp direct_call?({:call, mod, names, arity}, {{:., _, [target, fun]}, meta, args}, env)
       when is_atom(fun) and is_list(args) do
    name?(names, fun) and arity in [nil, call_arity(meta, args)] and
      Scope.expand(target, env) == mod
  end

  defp direct_call?({:call, mod, names, arity}, {fun, meta, args}, env)
       when is_atom(fun) and is_list(args) and fun not in @special_forms do
    n = call_arity(meta, args)
    arity in [nil, n] and imported?(env, mod, names, fun, n)
  end

  defp direct_call?(_pattern, _node, _env), do: false

  # A call made another way, which the AST says as plainly: `apply(M, :f, [a, b])` (also
  # `Kernel.apply/3` and `:erlang.apply/3`), `Function.capture(M, :f, 2)` and `defdelegate f(a, b), to: M`
  # (`as:` renames the function). The module and the function are atoms after expansion, and the
  # arguments a list of known length, as for debt tags (see its guide).
  defp indirect_call?({:call, mod, names, arity}, node, env) do
    case indirect(node, env) do
      {^mod, fun, arities} -> name?(names, fun) and (arity == nil or arity in arities)
      _ -> false
    end
  end

  defp indirect({:apply, _, [module, fun, args]}, env) do
    if imported?(env, Kernel, :apply, :apply, 3), do: applied(module, fun, args, env)
  end

  defp indirect({{:., _, [target, :apply]}, _, [module, fun, args]}, env) do
    if Scope.expand(target, env) in [Kernel, :erlang], do: applied(module, fun, args, env)
  end

  defp indirect({{:., _, [target, :capture]}, _, [module, fun, arity]}, env)
       when is_integer(arity) and arity >= 0 do
    with Function <- Scope.expand(target, env), do: callee(module, fun, [arity], env)
  end

  defp indirect({:defdelegate, _, [head, opts]}, env) when is_list(opts) do
    with {name, arities} <- head_arities(head),
         {:ok, target} <- Keyword.fetch(opts, :to) do
      callee(target, Keyword.get(opts, :as, name), arities, env)
    else
      _ -> nil
    end
  end

  defp indirect(_node, _env), do: nil

  defp applied(module, fun, args, env) do
    case list_length(args) do
      {:ok, n} -> callee(module, fun, [n], env)
      :error -> nil
    end
  end

  defp callee(module, fun, arities, env) do
    with mod when mod != nil <- Scope.expand(module, env),
         true <- is_atom(fun) and fun not in [nil, true, false] do
      {mod, fun, arities}
    else
      _ -> nil
    end
  end

  # A list of known length; the elements may be anything. A list with a tail (`[a | rest]`) has none.
  defp list_length(args) when is_list(args) do
    case Enum.split(args, -1) do
      {init, [{:|, _, [_head, []]}]} -> {:ok, length(init) + 1}
      {_init, [{:|, _, _}]} -> :error
      _ -> {:ok, length(args)}
    end
  end

  defp list_length(_args), do: :error

  # The name and the arities of a `defdelegate` head: a default argument gives it more than one.
  defp head_arities({:when, _, [head | _]}), do: head_arities(head)

  defp head_arities({name, _, args}) when is_atom(name) and is_list(args) do
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    {name, Enum.to_list((length(args) - defaults)..length(args))}
  end

  defp head_arities({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, [0]}
  defp head_arities(_head), do: nil

  defp call_arity(meta, args), do: Keyword.get(meta, :capture_arity, length(args))

  defp name?(:any, _fun), do: true
  defp name?(names, fun) when is_list(names), do: fun in names
  defp name?(name, fun), do: name == fun

  defp imported?(env, mod, names, fun, arity) do
    case List.keyfind(env.imports, mod, 0) do
      {^mod, {:only, only}} ->
        name?(names, fun) and {fun, arity} in only

      {^mod, {:except, except}} ->
        names != :any and name?(names, fun) and {fun, arity} not in except

      {^mod, :all} ->
        names != :any and name?(names, fun)

      nil ->
        false
    end
  end

  # `__MODULE__` reads as a variable in a quoted pattern but is the enclosing module: it matches
  # `__MODULE__` and an alias that expands to the module. The other special forms match themselves.
  defp same?({:__MODULE__, meta, ctx}, node, env) when is_list(meta) and is_atom(ctx) do
    case node do
      {:__MODULE__, _, node_ctx} when is_atom(node_ctx) -> true
      {:__aliases__, _, _} -> env.module != nil and Scope.expand(node, env) == env.module
      _ -> false
    end
  end

  defp same?({name, meta, ctx}, node, _env)
       when name in @own_names and is_list(meta) and is_atom(ctx),
       do: match?({^name, _, node_ctx} when is_atom(node_ctx), node)

  defp same?({name, meta, ctx}, _node, _env)
       when is_atom(name) and is_list(meta) and is_atom(ctx),
       do: true

  # A map matches as in Elixir: its keys are there, with these values, and others may be too. A map
  # update (`%{m | a: 1}`) has no pairs to look up and matches as a list.
  defp same?({:%{}, _, pairs}, {:%{}, _, node_pairs}, env)
       when is_list(pairs) and is_list(node_pairs) do
    if Enum.all?(pairs, &pair?/1) and Enum.all?(node_pairs, &pair?/1) do
      Enum.all?(pairs, fn {key, value} ->
        Enum.any?(node_pairs, fn {node_key, node_value} ->
          same?(key, node_key, env) and same?(value, node_value, env)
        end)
      end)
    else
      same?(pairs, node_pairs, env)
    end
  end

  # A remote call's module in the pattern (an alias as written, or an Erlang module) matches the
  # source's target after alias expansion, so `:ets.new(_, _)` matches `E.new(t, o)` under
  # `alias :ets, as: E`.
  defp same?({:., _, [p_target, p_fun]}, {:., _, [n_target, n_fun]}, env) do
    target? =
      case pattern_module(p_target) do
        nil -> same?(p_target, n_target, env)
        mod -> Scope.expand(n_target, env) == mod
      end

    target? and same?(p_fun, n_fun, env)
  end

  defp same?({:__aliases__, _, [{:__MODULE__, _, ctx} | rest]}, node, env) when is_atom(ctx) do
    env.module != nil and Scope.expand(node, env) == Module.concat([env.module | rest])
  end

  defp same?({:__aliases__, _, parts}, node, env) when is_list(parts) do
    Enum.all?(parts, &is_atom/1) and Scope.expand(node, env) == Module.concat(parts)
  end

  defp same?({form, _, args}, {node_form, _, node_args}, env),
    do: same?(form, node_form, env) and same?(args, node_args, env)

  defp same?({a, b}, {node_a, node_b}, env), do: same?(a, node_a, env) and same?(b, node_b, env)

  # A last `...` is the rest of the list, none of it included.
  defp same?(list, node_list, env) when is_list(list) and is_list(node_list) do
    case Enum.split(list, -1) do
      {init, [{:..., _, []}]} ->
        length(node_list) >= length(init) and
          Enum.all?(Enum.zip(init, node_list), fn {p, n} -> same?(p, n, env) end)

      _ ->
        length(list) == length(node_list) and
          Enum.all?(Enum.zip(list, node_list), fn {p, n} -> same?(p, n, env) end)
    end
  end

  defp same?(literal, node, _env), do: literal === node

  defp pair?({_, _}), do: true
  defp pair?(_), do: false

  defp pattern_module({:__aliases__, _, parts}) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1), do: Module.concat(parts)
  end

  defp pattern_module(atom) when is_atom(atom) and atom not in [nil, true, false], do: atom
  defp pattern_module(_target), do: nil
end
