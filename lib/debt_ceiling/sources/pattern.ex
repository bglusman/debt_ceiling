defmodule DebtCeiling.Sources.Pattern do
  @moduledoc """
  Counts occurrences of a declared pattern in Elixir source, on the AST only (no compilation).

  Pattern forms (`pattern:`):

    * `{:call, Module, :fun | [:fun] | :any}` and `{:call, Module, :fun | [:fun] | :any, arity}` - a
      remote call after alias expansion, a piped call (the piped value counts in the arity) or a
      capture (`&Module.fun/2`). An unqualified call counts when `Module` is imported and the import's
      `only:`/`except:` allow that name and arity. The AST alone does not say what a module exports,
      so with `:any` an unqualified call counts only when `only:` names it. Calls inside typespecs do
      not count.
    * `{:module, Module}` - each reference to the module (aliases expanded), including `import`, `use`
      and typespecs, but not the `alias` line itself.
    * `{:struct, Module}` - `%Module{}` construction, match or update. Structs inside typespecs do
      not count: a type is not a runtime use.
    * `{:attribute, :name}` - each `@name`, set or read.
    * `{:match, quoted}` - a structural match of the quoted pattern: metadata is ignored, `_` and any
      variable match any subtree, and aliases in the source are expanded while aliases in the pattern
      are taken as written (full names).

  `allowed_in:` lists files (exact paths or globs) where nothing is counted. `exempt_marker:` is a
  comment text: a comment containing it after code on a line exempts that line only; a comment
  containing it alone on its line exempts the next line. Only `.ex` and `.exs` files are read.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Files, Finding}
  alias DebtCeiling.AST.Scope
  alias DebtCeiling.Sources.Pattern.Options

  @typespecs [:spec, :type, :typep, :opaque, :callback, :macrocallback]
  @special_forms Kernel.SpecialForms.__info__(:macros) |> Keyword.keys() |> Enum.uniq()

  @impl true
  def id, do: :pattern

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def option_keys, do: [:pattern, :allowed_in, :exempt_marker]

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
          "AST (aliases and imports resolved; nothing is compiled).",
        "Not counted in: #{allowed_in(opts)}",
        "Exempt: #{exempt}"
      ],
      "\n"
    )
  end

  defp allowed_in(opts) do
    case Keyword.get(opts, :allowed_in, []) do
      [] -> "(no files)"
      globs -> Enum.join(globs, ", ")
    end
  end

  @impl true
  def findings(%Context{} = ctx, opts) do
    with {:ok, opts} <- validate_opts(opts) do
      allowed? = Files.glob_matcher(Keyword.get(opts, :allowed_in, []))

      run = %{
        rule: ctx.rule.name,
        pattern: opts[:pattern],
        marker: opts[:exempt_marker],
        message: opts[:message] || Options.describe(opts[:pattern])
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
          {:ok, per_file |> Enum.reverse() |> Enum.concat() |> Finding.assign_fingerprints()}

        error ->
          error
      end
    end
  end

  defp file_findings(root, file, run) do
    with {:ok, source} <- read(root, file),
         {:ok, ast, comments} <- parse(source, file) do
      exempt = exempt_lines(comments, run.marker)

      ast
      |> prepare(run.pattern)
      |> Scope.walk([], fn node, env, acc ->
        if matches?(run.pattern, node, env), do: [{line(node), env.scope} | acc], else: acc
      end)
      |> Enum.reverse()
      |> Enum.reject(fn {line, _scope} -> line in exempt end)
      |> Enum.map(fn {line, scope} ->
        Finding.new(
          rule: run.rule,
          kind: :pattern,
          file: file,
          line: line,
          scope: scope,
          message: run.message
        )
      end)
      |> then(&{:ok, &1})
    end
  end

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

  # Typespecs are dropped for call and struct patterns (`String.t()` in a spec is not a call, nor
  # `%M{}` in a type a use). For call patterns, pipes become ordinary calls and captures carry their
  # arity.
  defp prepare(ast, pattern) when elem(pattern, 0) in [:call, :struct],
    do: Macro.prewalk(ast, &normalize(&1, pattern))

  defp prepare(ast, _pattern), do: ast

  defp normalize({:@, meta, [{kind, kind_meta, args}]}, _pattern)
       when kind in @typespecs and is_list(args),
       do: {:@, meta, [{kind, kind_meta, nil}]}

  defp normalize({:|>, _, [left, {call, meta, args}]}, {:call, _, _, _})
       when is_list(args) and call != :__aliases__,
       do: {call, meta, [left | args]}

  defp normalize({:&, _, [{:/, _, [{call, meta, args}, arity]}]}, {:call, _, _, _})
       when is_integer(arity) and (args == [] or is_atom(args)),
       do: {call, [capture_arity: arity] ++ meta, []}

  defp normalize(node, {:call, mod, names}), do: normalize(node, {:call, mod, names, nil})
  defp normalize(node, _pattern), do: node

  defp matches?({:call, mod, names}, node, env), do: matches?({:call, mod, names, nil}, node, env)

  defp matches?({:call, mod, names, arity}, {{:., _, [target, fun]}, meta, args}, env)
       when is_atom(fun) and is_list(args) do
    name?(names, fun) and arity in [nil, call_arity(meta, args)] and
      Scope.expand(target, env) == mod
  end

  defp matches?({:call, mod, names, arity}, {fun, meta, args}, env)
       when is_atom(fun) and is_list(args) and fun not in @special_forms do
    n = call_arity(meta, args)
    arity in [nil, n] and imported?(env, mod, names, fun, n)
  end

  defp matches?({:module, mod}, {:__aliases__, _, _} = node, env),
    do: Scope.expand(node, env) == mod

  defp matches?({:module, mod}, {{:., _, [target, _fun]}, _, args}, _env)
       when is_atom(target) and is_list(args),
       do: target == mod

  defp matches?({:struct, mod}, {:%, _, [name, {:%{}, _, _}]}, env),
    do: Scope.expand(name, env) == mod

  defp matches?({:attribute, name}, {:@, _, [{name, _, _}]}, _env), do: true
  defp matches?({:match, pattern}, node, env), do: same?(pattern, node, env)
  defp matches?(_pattern, _node, _env), do: false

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

  defp same?({name, meta, ctx}, _node, _env)
       when is_atom(name) and is_list(meta) and is_atom(ctx),
       do: true

  defp same?({:__aliases__, _, parts}, node, env) when is_list(parts) do
    Enum.all?(parts, &is_atom/1) and Scope.expand(node, env) == Module.concat(parts)
  end

  defp same?({form, _, args}, {node_form, _, node_args}, env),
    do: same?(form, node_form, env) and same?(args, node_args, env)

  defp same?({a, b}, {node_a, node_b}, env), do: same?(a, node_a, env) and same?(b, node_b, env)

  defp same?(list, node_list, env) when is_list(list) and is_list(node_list) do
    length(list) == length(node_list) and
      Enum.all?(Enum.zip(list, node_list), fn {p, n} -> same?(p, n, env) end)
  end

  defp same?(literal, node, _env), do: literal === node
end
