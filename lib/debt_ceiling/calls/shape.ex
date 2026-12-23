defmodule DebtCeiling.Calls.Shape do
  @moduledoc false
  # Checks that a term read from a record file has the shape `DebtCeiling.Calls` documents.

  @outline_keys [
    :callees,
    :calls,
    :compiled_at,
    :complete,
    :errors,
    :file,
    :modules,
    :sha256,
    :version
  ]
  @record_keys @outline_keys -- [:callees]

  @doc false
  @spec record?(term()) :: boolean()
  def record?(term), do: fields?(term, @record_keys) and list_of?(term.calls, &call?/1)

  @doc false
  # The packed calls are looked at when they are unpacked.
  @spec outline?(term()) :: boolean()
  def outline?(term) do
    fields?(term, @outline_keys) and is_binary(term.calls) and list_of?(term.callees, &callee?/1)
  end

  defp fields?(%{} = term, keys) do
    Enum.sort(Map.keys(term)) == keys and is_binary(term.file) and is_binary(term.sha256) and
      is_binary(term.version) and is_integer(term.compiled_at) and
      term.complete in [true, false, :rescued] and list_of?(term.errors, &is_binary/1) and
      list_of?(term.modules, &is_atom/1)
  end

  defp fields?(_term, _keys), do: false

  defp list_of?(list, check),
    do: is_list(list) and not List.improper?(list) and Enum.all?(list, check)

  # There are hundreds of thousands of calls, so no list is built for each.
  defp call?(%{at: at} = call) when map_size(call) == 6, do: at?(at) and call_fields?(call)
  defp call?(call) when map_size(call) == 5, do: call_fields?(call)
  defp call?(_call), do: false

  defp call_fields?(%{
         caller: caller,
         callee: callee,
         line: line,
         kind: kind,
         via_macro: via_macro
       }) do
    is_integer(line) and line >= 0 and is_atom(kind) and is_boolean(via_macro) and
      caller?(caller) and callee?(callee)
  end

  defp call_fields?(_call), do: false

  defp at?({file, line}), do: is_binary(file) and is_integer(line) and line >= 0
  defp at?(_at), do: false

  defp caller?({module, :body}) when is_atom(module), do: true
  defp caller?(caller), do: mfa?(caller)

  defp callee?({module, use}) when is_atom(module) and use in [:struct, :import], do: true
  defp callee?(callee), do: mfa?(callee)

  defp mfa?({module, fun, arity}), do: is_atom(module) and is_atom(fun) and is_integer(arity)
  defp mfa?(_term), do: false
end
