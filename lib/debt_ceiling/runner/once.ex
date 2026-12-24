defmodule DebtCeiling.Runner.Once do
  @moduledoc false
  # What a run does at most once, however many of its rules need it (compiling the project, listing,
  # reading and parsing the files): the results, by key. `DebtCeiling.Context` carries it to the sources.
  #
  # The work on a checkout is keyed by its root (`{:listing | :read | :parse, root, ...}`), so HEAD and the
  # base side never share it, and `drop_root/2` lets go of a checkout's when it is done with. It is read by
  # the processes that work on files in parallel: a result is copied to the reader, as the table holds it.
  #
  # The files read and parsed are kept for the rules that come after only, and only up to a limit, because
  # their parses are about 16 times the size of the source:
  #
  #   * Before the rules run, each says which files it will ask for (`plan/4`). A file is kept while a rule
  #     that has not started yet may ask for it, and dropped when the last of them is done (`finish/3`). A
  #     rule that runs alone, or the last to ask for a file, keeps nothing: it costs what it did before
  #     the rules shared.
  #   * What is kept never exceeds `@kept_limit` bytes of source (a read and a parse of a file each count
  #     the file's size). Past it a file is parsed again by the next rule that asks: slower, never wrong.

  @opaque t :: :ets.table()

  # Bytes of source that read and parse results may stand for at once. A parse of a file is about 16
  # times its source in memory, so this is some 0.6 GB at the most, whatever the size of the project.
  @kept_limit 40_000_000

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
  # The same for a result about `file` of the checkout at `root`: `fun` gives `{result, size}`, the bytes
  # of source it stands for. The result is kept only while a rule that has not started may ask for the
  # file, and within the limit.
  @spec file(t() | nil, String.t(), String.t(), term(), (-> {result, non_neg_integer()})) ::
          result
        when result: term()
  def file(nil, _root, _file, _key, fun), do: elem(fun.(), 0)

  def file(table, root, file, key, fun) do
    case :ets.lookup(table, key) do
      [{^key, result, _size}] ->
        result

      [] ->
        {result, size} = fun.()
        if wanted?(table, root, file), do: keep(table, key, result, size)
        result
    end
  end

  defp keep(table, key, result, size) do
    if charge(table, size) do
      # Another process may have been first: its entry stays, and this one's share goes back.
      unless :ets.insert_new(table, {key, result, size}), do: refund(table, size)
    end
  end

  defp charge(table, size) do
    if :ets.update_counter(table, :kept, {2, size}, {:kept, 0}) <= @kept_limit do
      true
    else
      refund(table, size)
      false
    end
  end

  defp refund(table, size), do: :ets.update_counter(table, :kept, {2, -size}, {:kept, 0})

  defp wanted?(table, root, file) do
    case :ets.lookup(table, {:want, root, file}) do
      [{_key, count}] -> count > 0
      [] -> false
    end
  end

  @doc false
  # The rule `name` will ask for `files` of the checkout at `root` when its turn comes.
  @spec plan(t() | nil, String.t(), atom(), [String.t()]) :: :ok
  def plan(nil, _root, _name, _files), do: :ok

  def plan(table, root, name, files) do
    :ets.insert(table, {{:plan, root, name}, files})
    for file <- files, do: want(table, root, file, 1)
    :ok
  end

  @doc false
  # The rule `name` starts: its planned files (none if it has no plan), which it no longer waits to ask
  # for.
  @spec begin(t() | nil, String.t(), atom()) :: [String.t()]
  def begin(nil, _root, _name), do: []

  def begin(table, root, name) do
    case :ets.take(table, {:plan, root, name}) do
      [{_key, files}] ->
        for file <- files, do: want(table, root, file, -1)
        files

      [] ->
        []
    end
  end

  defp want(table, root, file, by),
    do: :ets.update_counter(table, {:want, root, file}, {2, by}, {{:want, root, file}, 0})

  @doc false
  # The rule that began with `files` is done: what was kept of a file that no rule left will ask for goes.
  @spec finish(t() | nil, String.t(), [String.t()]) :: :ok
  def finish(nil, _root, _files), do: :ok

  def finish(table, root, files) do
    for file <- files, not wanted?(table, root, file) do
      forget(table, [{{:read, root, file}, :_, :"$1"}, {{:parse, root, file, :_}, :_, :"$1"}])
    end

    :ok
  end

  # Deletes the entries that match each head and gives their sizes back.
  defp forget(table, heads) do
    for head <- heads do
      sizes = :ets.select(table, [{head, [], [:"$1"]}])
      :ets.match_delete(table, head_pattern(head))
      refund(table, Enum.sum(sizes))
    end

    :ok
  end

  defp head_pattern({key, _result, _size}), do: {key, :_, :_}

  @doc false
  # Forgets the listing, the files read and parsed and the plans of the checkout at `root`.
  @spec drop_root(t() | nil, String.t()) :: :ok
  def drop_root(nil, _root), do: :ok

  def drop_root(table, root) do
    :ets.match_delete(table, {{:listing, root, :_}, :_})

    forget(table, [{{:read, root, :_}, :_, :"$1"}, {{:parse, root, :_, :_}, :_, :"$1"}])
    :ets.match_delete(table, {{:want, root, :_}, :_})
    :ets.match_delete(table, {{:plan, root, :_}, :_})
    :ok
  end
end
