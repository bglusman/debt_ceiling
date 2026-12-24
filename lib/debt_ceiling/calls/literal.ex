defmodule DebtCeiling.Calls.Literal do
  @moduledoc false
  # Reads the calls that `apply/3` and `Function.capture/3` make with a literal module, function and
  # argument list (or arity) from a compiled module's debug info.
  #
  # The tracer sees only that `apply/3` was called, not with what. The debug info holds the definitions
  # after expansion, where every form of the call (`apply/3`, `Kernel.apply/3`, `:erlang.apply/3`, a pipe
  # into it, an alias or `__MODULE__` for the module) is `:erlang.apply(module, fun, args)`, and
  # `Function.capture/3` is `:erlang.make_fun(module, fun, arity)`. Both keep the line and column of the
  # call as written, which is how the tracer matches them with the events it saw.

  @type found :: %{
          site: {{atom(), arity()}, non_neg_integer() | nil, non_neg_integer() | nil, atom()},
          caller: {module(), atom(), arity()},
          callee: {module(), atom(), arity()},
          via_macro: boolean(),
          kind: :apply | :capture
        }

  @doc false
  # The literal calls inside the module's functions, in definition order. Calls in the module body are not
  # in the definitions. `{:error, message}` when the debug info cannot be read: it was left out of the
  # module (`debug_info: false`), or is of a form this version does not know.
  @spec read(module(), binary()) :: {:ok, [found()]} | {:error, String.t()}
  def read(module, bytecode) do
    with {:ok, definitions} <- definitions(module, bytecode) do
      {:ok, Enum.flat_map(definitions, &in_definition(module, &1))}
    end
  rescue
    exception -> {:error, "cannot read the debug info: " <> Exception.message(exception)}
  catch
    kind, reason ->
      {:error, "cannot read the debug info: " <> Exception.format_banner(kind, reason)}
  end

  defp definitions(module, bytecode) do
    case :beam_lib.chunks(bytecode, [:debug_info]) do
      {:ok, {_module, [debug_info: {:debug_info_v1, _backend, :none}]}} ->
        {:error, "the module has no debug info (debug_info: false)"}

      {:ok, {_module, [debug_info: {:debug_info_v1, backend, data}]}} ->
        case backend.debug_info(:elixir_v1, module, data, []) do
          {:ok, %{definitions: definitions}} -> {:ok, definitions}
          _ -> {:error, "the debug info is not in a form this version reads"}
        end

      {:ok, {_module, [debug_info: :no_debug_info]}} ->
        {:error, "the module has no debug info (debug_info: false)"}

      _ ->
        {:error, "the module's debug info cannot be read"}
    end
  end

  defp in_definition(module, {{name, arity}, _kind, _meta, clauses}) do
    for {_meta, _args, _guards, body} <- clauses,
        found <- body |> nodes() |> Enum.reverse(),
        do: Map.put(found, :caller, {module, name, arity}) |> with_site({name, arity})
  end

  defp with_site(%{line: line, column: column, kind: kind} = found, fun),
    do: found |> Map.drop([:line, :column]) |> Map.put(:site, {fun, line, column, kind})

  defp nodes(body) do
    {_body, found} = Macro.prewalk(body, [], &collect/2)
    found
  end

  defp collect({{:., _, [:erlang, :apply]}, meta, [module, fun, args]} = node, found)
       when is_atom(module) and is_atom(fun) do
    case length_of(args) do
      {:ok, arity} -> {node, [found(meta, :apply, {module, fun, arity}) | found]}
      :error -> {node, found}
    end
  end

  defp collect({{:., _, [:erlang, :make_fun]}, meta, [module, fun, arity]} = node, found)
       when is_atom(module) and is_atom(fun) and is_integer(arity) and arity >= 0,
       do: {node, [found(meta, :capture, {module, fun, arity}) | found]}

  defp collect(node, found), do: {node, found}

  defp found(meta, kind, callee),
    do: %{
      line: meta[:line],
      column: meta[:column],
      kind: kind,
      callee: callee,
      via_macro: Keyword.get(meta, :generated) == true or Keyword.has_key?(meta, :keep)
    }

  # A list of known length: the elements may be anything. `[a | []]` is one the AST writes with a `|`.
  defp length_of(args) when is_list(args) do
    case Enum.split(args, -1) do
      {init, [{:|, _, [_head, []]}]} -> {:ok, length(init) + 1}
      {_init, [{:|, _, _}]} -> :error
      _ -> if List.improper?(args), do: :error, else: {:ok, length(args)}
    end
  end

  defp length_of(_args), do: :error
end
