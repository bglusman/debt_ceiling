defmodule DebtCeiling.Compiler.PrivateTags do
  @moduledoc false
  # Finds `@doc debt:` above a private definition. Elixir drops the docs of private functions, the
  # metadata without a warning, so such a tag never reaches the compiled docs.

  @private [:defp, :defmacrop, :defguardp]
  # These start with `def` and define no function.
  @other [:defmodule, :defprotocol, :defimpl, :defoverridable]
  @callbacks [:callback, :macrocallback]

  @doc false
  # `{line of the @doc, "name/arity"}` for each one in `source`, by line. Source that does not parse has
  # none: the compiler has already refused it.
  @spec scan(String.t()) :: [{pos_integer(), String.t()}]
  def scan(source) do
    with true <- String.valid?(source) and String.contains?(source, "debt"),
         {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false) do
      {_ast, found} = Macro.prewalk(ast, [], &{&1, in_block(&1) ++ &2})
      Enum.sort(found)
    else
      _ -> []
    end
  end

  # A doc belongs to the next definition of its own block.
  defp in_block({:__block__, _meta, expressions}) when is_list(expressions) do
    {_pending, found} =
      Enum.reduce(expressions, {nil, []}, fn expression, {pending, found} ->
        case expression do
          {:@, meta, [{:doc, _, [doc]}]} ->
            {if(debt?(doc), do: meta[:line], else: pending), found}

          {:@, _, [{callback, _, _}]} when callback in @callbacks ->
            {nil, found}

          {kind, _, [head | _]} when kind in @private and pending != nil ->
            {nil, [{pending, name(head)} | found]}

          {call, _, [_ | _]} ->
            {if(defines?(call), do: nil, else: pending), found}

          _ ->
            {pending, found}
        end
      end)

    found
  end

  defp in_block(_node), do: []

  # Any other `def...` is taken for a public definition, a project's own macro (`defmemo`) too: which
  # function it defines is not in the source.
  defp defines?({:., _, [_module, name]}), do: defines?(name)

  defp defines?(name),
    do: is_atom(name) and name not in @other and String.starts_with?(Atom.to_string(name), "def")

  defp debt?(doc), do: is_list(doc) and Enum.any?(doc, &match?({:debt, _}, &1))

  defp name({:when, _, [head | _]}), do: name(head)

  defp name({name, _, args}) do
    arity = if is_list(args), do: length(args), else: 0
    "#{if is_atom(name), do: name, else: Macro.to_string(name)}/#{arity}"
  end

  defp name(other), do: Macro.to_string(other)
end
