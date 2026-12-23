defmodule DebtCeiling.Runner.Once do
  @moduledoc false
  # What a run does at most once, however many of its rules need it (compiling the project, listing,
  # reading and parsing the files): the results, by key. `DebtCeiling.Context` carries it to the sources.
  #
  # The work on a checkout is keyed by its root (`{:listing | :read | :parse, root, ...}`), so HEAD and the
  # base side never share it, and `drop_root/2` lets go of a checkout's when it is done with. It is read by
  # the processes that work on files in parallel: a result is copied to the reader, as the table holds it.

  @opaque t :: :ets.table()

  @doc false
  # Calls `fun` with the results of a new run, and drops them afterwards.
  @spec scope((t() -> result)) :: result when result: term()
  def scope(fun) do
    table = :ets.new(__MODULE__, [:public, read_concurrency: true])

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

  @doc false
  # Forgets the listing, the files read and the files parsed of the checkout at `root`.
  @spec drop_root(t() | nil, String.t()) :: :ok
  def drop_root(nil, _root), do: :ok

  def drop_root(table, root) do
    :ets.match_delete(table, {{:listing, root, :_}, :_})
    :ets.match_delete(table, {{:read, root, :_}, :_})
    :ets.match_delete(table, {{:parse, root, :_, :_}, :_})
    :ok
  end
end
