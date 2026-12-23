defmodule DebtCeiling.Calls.Shape do
  @moduledoc false
  # Checks that a term read from a record file has the shape `DebtCeiling.Calls` documents.

  @record_keys Enum.sort([:file, :sha256, :version, :compiled_at, :complete, :calls, :errors])
  @call_keys Enum.sort([:caller, :callee, :line, :kind, :via_macro])

  @doc false
  @spec record?(term()) :: boolean()
  def record?(%{} = record) do
    Enum.sort(Map.keys(record)) == @record_keys and is_binary(record.file) and
      is_binary(record.sha256) and is_binary(record.version) and is_integer(record.compiled_at) and
      record.complete in [true, false, :rescued] and
      list_of?(record.errors, &is_binary/1) and list_of?(record.calls, &call?/1)
  end

  def record?(_term), do: false

  defp list_of?(list, check),
    do: is_list(list) and not List.improper?(list) and Enum.all?(list, check)

  defp call?(%{at: at} = call), do: at?(at) and call?(Map.delete(call, :at))

  defp call?(%{} = call) do
    Enum.sort(Map.keys(call)) == @call_keys and caller?(call.caller) and callee?(call.callee) and
      is_integer(call.line) and call.line >= 0 and is_atom(call.kind) and
      is_boolean(call.via_macro)
  end

  defp call?(_call), do: false

  defp at?({file, line}), do: is_binary(file) and is_integer(line) and line >= 0
  defp at?(_at), do: false

  defp caller?({module, :body}) when is_atom(module), do: true
  defp caller?(caller), do: mfa?(caller)

  defp callee?({module, use}) when is_atom(module) and use in [:struct, :import], do: true
  defp callee?(callee), do: mfa?(callee)

  defp mfa?({module, fun, arity}), do: is_atom(module) and is_atom(fun) and is_integer(arity)
  defp mfa?(_term), do: false
end
