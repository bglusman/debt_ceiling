defmodule DebtCeiling.ManyFiles do
  @moduledoc false
  # For work on every file of a project, which the compiler does on each `mix compile`: several files at a
  # time, and without Erlang's file server, a single process that all other calls of `File` in the VM queue
  # for.

  # Below this a process costs more than it saves.
  @few 32
  @processes 8

  # Looking at a file is so little work that more processes only get in each other's way in the kernel.
  @stat_processes 4

  @doc false
  # `Enum.map/2` in several processes when the list is long. `fun` must not raise.
  @spec map([a], (a -> b), pos_integer()) :: [b] when a: term(), b: term()
  def map(list, fun, processes \\ @processes) do
    count = length(list)
    processes = min(System.schedulers_online(), processes)

    if count <= @few or processes == 1 do
      Enum.map(list, fun)
    else
      list
      |> Enum.chunk_every(div(count, processes) + 1)
      |> Task.async_stream(&Enum.map(&1, fun), max_concurrency: processes, timeout: :infinity)
      |> Enum.flat_map(fn {:ok, results} -> results end)
    end
  end

  @doc false
  # As `File.read/1`. Erlang/OTP before 27 has no such option: there it is `File.read/1`.
  @spec read(Path.t()) :: {:ok, binary()} | {:error, File.posix()}
  if {:read_file, 2} in :file.module_info(:exports),
    do: def(read(path), do: :file.read_file(path, [:raw])),
    else: def(read(path), do: File.read(path))

  @doc false
  # `stat/1` of each path, in the order given.
  @spec stats([Path.t()]) :: [{Path.t(), {:ok, File.Stat.t()} | {:error, File.posix()}}]
  def stats(paths), do: map(paths, &{&1, stat(&1)}, @stat_processes)

  @doc false
  # As `File.stat/2` with `time: :posix`.
  @spec stat(Path.t()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  def stat(path) do
    case :file.read_file_info(path, [:raw, time: :posix]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info)}
      error -> error
    end
  end
end
