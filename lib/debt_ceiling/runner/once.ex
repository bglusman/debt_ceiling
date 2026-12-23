defmodule DebtCeiling.Runner.Once do
  @moduledoc false
  # What a run does at most once, however many of its rules need it (compiling the project): the results,
  # by key. `DebtCeiling.Context` carries it to the sources.

  @opaque t :: :ets.table()

  @doc false
  # Calls `fun` with the results of a new run, and drops them afterwards.
  @spec scope((t() -> result)) :: result when result: term()
  def scope(fun) do
    table = :ets.new(__MODULE__, [:public])

    try do
      fun.(table)
    after
      :ets.delete(table)
    end
  end

  @doc false
  # The result that `fun` gave for `key` in this run, calling it the first time. Without a run (nil: a
  # source called directly) it is called each time.
  @spec run(t() | nil, term(), (-> result)) :: result when result: term()
  def run(nil, _key, fun), do: fun.()

  def run(table, key, fun) do
    case :ets.lookup(table, key) do
      [{^key, result}] ->
        result

      [] ->
        result = fun.()
        :ets.insert(table, {key, result})
        result
    end
  end
end
