defmodule DebtCeiling.AtomicFile do
  @moduledoc false
  # Writes a file through a temporary file beside it and a rename, so a reader never sees half a file.
  #
  # The temporary file is `.<name>.<os pid>.<unique>.tmp`: the OS pid keeps two VMs (two `mix` runs
  # in one project) from sharing a name, the unique integer two writes in one VM. A failed write
  # removes it; a crash between the write and the rename leaves it behind, and `temp?/2` lets a caller
  # find such files to clean up.

  @doc false
  @spec write(Path.t(), iodata()) :: :ok | {:error, String.t()}
  def write(path, iodata) do
    temp = temp_path(path)

    # Raw: without it Erlang starts a process for each file, through its file server.
    with :ok <- File.write(temp, iodata, [:raw]),
         :ok <- File.rename(temp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(temp)
        {:error, to_string(:file.format_error(reason))}
    end
  end

  @doc false
  @spec temp_path(Path.t()) :: Path.t()
  def temp_path(path) do
    Path.join(
      Path.dirname(path),
      ".#{Path.basename(path)}.#{System.pid()}.#{System.unique_integer([:positive])}.tmp"
    )
  end

  @doc false
  # True when `name` is a temporary file of the target named `basename` (also the
  # `.<name>.<unique>.tmp` names of earlier versions).
  @spec temp?(String.t(), String.t()) :: boolean()
  def temp?(basename, name) do
    Regex.match?(~r/\A\.#{Regex.escape(basename)}\.(?:[0-9]+\.)?[0-9]+\.tmp\z/, name)
  end
end
