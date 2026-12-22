defmodule DebtCeiling.Packs do
  @moduledoc false
  # Named sets of rules shipped with the package, enabled with `packs:` in the config.
  #
  # No packs are defined yet.

  @packs []

  @doc "Returns the rules of a pack as a keyword list, or `:error` when the pack is unknown."
  @spec rules(atom()) :: {:ok, keyword()} | :error
  def rules(name) when is_atom(name), do: Keyword.fetch(@packs, name)

  @doc "The names of the known packs."
  @spec names() :: [atom()]
  def names, do: @packs |> Keyword.keys() |> Enum.sort()
end
