defmodule DebtCeiling.Calls do
  @moduledoc false
  # The call records `DebtCeiling.Tracer` writes: one ETF file per compiled source file, in the calls
  # directory (`_build/<env>/debt_ceiling/calls/`), named by the SHA-256 of the file's path relative
  # to the root. A record is
  #
  #     %{
  #       file: rel,
  #       sha256: content hash,
  #       version: package version,
  #       complete: boolean,
  #       calls: [call],
  #       errors: [String.t()]
  #     }
  #
  # where a call is `%{caller:, callee:, line:, kind:, via_macro:}`: the caller is `{module, fun,
  # arity}` or `{module, :body}` (module-body code), the callee `{module, fun, arity}` or `{module,
  # :struct}` (a struct expansion) or `{module, :import}`, the kind the tracer event's name. A call
  # whose code is located in another file than the one compiled (`@file`, `location: :keep`) also has
  # `at: {file, line}`, for display; its `line` is then that file's line. `errors` holds what went wrong
  # inside the tracer for that file (it never raises into the compiler).
  #
  # `complete` is false when a module of the file failed to compile, so later calls may be missing.
  #
  # A record is current when it is complete, its hash matches the file's content and its version the
  # package's. Content, not mtime, decides, so a CI cache restored with reset mtimes stays current.
  #
  # Two application env keys, internal and for tests only, override where records go:
  # `:debt_ceiling, :calls_dir` (the calls directory) and `:debt_ceiling, :root` (the directory record
  # paths are relative to).

  alias DebtCeiling.AtomicFile

  @type caller :: {module(), atom(), arity()} | {module(), :body}
  @type callee :: {module(), atom(), arity()} | {module(), :struct | :import}
  @type call :: %{
          required(:caller) => caller(),
          required(:callee) => callee(),
          required(:line) => non_neg_integer(),
          required(:kind) => atom(),
          required(:via_macro) => boolean(),
          optional(:at) => {String.t(), non_neg_integer()}
        }
  @type t :: %{
          file: String.t(),
          sha256: String.t(),
          version: String.t(),
          complete: boolean(),
          calls: [call()],
          errors: [String.t()]
        }

  @type stale_reason :: :missing | :outdated | :incomplete

  # The package's own version, fixed when it is compiled: a record written by another version may
  # hold calls of another shape.
  @version Mix.Project.config()[:version]

  @record_keys Enum.sort([:file, :sha256, :version, :complete, :calls, :errors])
  @call_keys Enum.sort([:caller, :callee, :line, :kind, :via_macro])

  # A temporary file younger than this may belong to a compile still running.
  @temp_seconds 60

  @doc false
  @spec version() :: String.t()
  def version, do: @version

  @doc false
  # Lower-case hex SHA-256 of a file's content.
  @spec hash(iodata()) :: String.t()
  def hash(content), do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  @doc false
  @spec record_path(Path.t(), String.t()) :: Path.t()
  def record_path(calls_dir, rel), do: Path.join(calls_dir, hash(rel) <> ".etf")

  @doc false
  # The directory record paths are relative to: the `:root` env override, else the umbrella root
  # when the current Mix project is an umbrella child (its lockfile lives in an ancestor directory),
  # else the current directory.
  @spec root() :: Path.t()
  def root do
    case Application.fetch_env(:debt_ceiling, :root) do
      {:ok, root} when is_binary(root) -> Path.expand(root)
      _ -> mix_root(File.cwd!())
    end
  end

  defp mix_root(cwd) do
    with true <- mix_project?(),
         lockfile when is_binary(lockfile) <- Mix.Project.config()[:lockfile],
         dir = lockfile |> Path.expand(cwd) |> Path.dirname(),
         {:ok, _} <- relative(cwd, dir) do
      dir
    else
      _ -> cwd
    end
  end

  @doc false
  # The calls directory: the `:calls_dir` env override, else `debt_ceiling/calls` under the current
  # Mix project's build path, else nil (no Mix project: nothing is recorded).
  @spec calls_dir() :: Path.t() | nil
  def calls_dir do
    case Application.fetch_env(:debt_ceiling, :calls_dir) do
      {:ok, dir} when is_binary(dir) ->
        Path.expand(dir)

      _ ->
        if mix_project?(),
          do: Path.expand(Path.join(Mix.Project.build_path(), "debt_ceiling/calls"))
    end
  end

  # Mix may be absent (plain `elixirc`) or not running a project.
  defp mix_project? do
    Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil
  catch
    :exit, _ -> false
  end

  @doc false
  # `file` relative to `root`, with `/`, when it is inside it (not the root itself); `:error` otherwise.
  @spec relative(Path.t(), Path.t()) :: {:ok, String.t()} | :error
  def relative(file, root) do
    file = Path.split(Path.expand(file))
    root = Path.split(Path.expand(root))

    if length(file) > length(root) and List.starts_with?(file, root),
      do: {:ok, Enum.join(Enum.drop(file, length(root)), "/")},
      else: :error
  end

  @doc false
  # Writes a record through `AtomicFile`, creating the directory.
  @spec write(Path.t(), t()) :: :ok | {:error, String.t()}
  def write(calls_dir, %{file: rel} = record) do
    path = record_path(calls_dir, rel)

    with :ok <- mkdir(calls_dir),
         :ok <- AtomicFile.write(path, :erlang.term_to_binary(record)) do
      :ok
    else
      {:error, reason} -> {:error, "cannot write #{path}: #{reason}"}
    end
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, to_string(:file.format_error(reason))}
    end
  end

  @doc false
  # Every readable, well-formed record in the directory, by file. Anything else (a corrupt or
  # misplaced record) is left out, so the file it belonged to reads as stale. Outdated and incomplete
  # records are included: `stale/3` tells them apart.
  @spec read_all(Path.t()) :: %{String.t() => t()}
  def read_all(calls_dir) do
    for {_path, {:ok, record}} <- scan(calls_dir), into: %{}, do: {record.file, record}
  end

  @doc false
  # The files (relative to `root`, as `DebtCeiling.Files` lists them) without a current record, sorted,
  # each with the reason:
  #
  #   * `:missing`: no readable record;
  #   * `:outdated`: the record is of other content (or the file cannot be read) or was written by
  #     another package version;
  #   * `:incomplete`: the record is of this content, but a module of the file failed to compile. After
  #     a compile that succeeded, the file rescued that failure, and compiling it again gives the same.
  #
  # The parallel compiler can count a file as done before the file's `:stop` event, which writes the
  # record. Straight after a compile in the same VM a record may thus still be missing for a moment:
  # callers should check again briefly before they act on `:missing`.
  @spec stale(Path.t(), [String.t()], Path.t()) :: [{String.t(), stale_reason()}]
  def stale(root, files, calls_dir) do
    for rel <- Enum.sort(files),
        reason = stale_reason(root, rel, calls_dir),
        do: {rel, reason}
  end

  defp stale_reason(root, rel, calls_dir) do
    case read(record_path(calls_dir, rel)) do
      {:ok, record} ->
        cond do
          not matches?(record, root) -> :outdated
          not record.complete -> :incomplete
          true -> nil
        end

      :invalid ->
        :missing
    end
  end

  defp matches?(record, root) do
    with true <- record.version == @version,
         {:ok, content} <- File.read(Path.join(root, record.file)) do
      record.sha256 == hash(content)
    else
      _ -> false
    end
  end

  @doc false
  # Removes the records of files no longer under `root`, corrupt records and temporary files left by
  # an interrupted write (a minute old or more); returns the files whose records went, sorted. Other
  # files are left alone.
  @spec prune(Path.t(), Path.t()) :: [String.t()]
  def prune(root, calls_dir) do
    temps = temp_files(calls_dir)
    Enum.each(temps, &File.rm/1)

    calls_dir
    |> scan()
    |> Enum.flat_map(fn
      {path, {:ok, record}} ->
        if File.regular?(Path.join(root, record.file)),
          do: [],
          else: [remove(path, record.file)]

      {path, :invalid} ->
        _ = File.rm(path)
        []
    end)
    |> Enum.sort()
  end

  defp remove(path, rel) do
    _ = File.rm(path)
    rel
  end

  defp temp_files(calls_dir) do
    case File.ls(calls_dir) do
      {:ok, names} ->
        for name <- names,
            target = temp_target(name),
            target != nil and AtomicFile.temp?(target, name),
            path = Path.join(calls_dir, name),
            old?(path),
            do: path

      {:error, _} ->
        []
    end
  end

  defp old?(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> System.os_time(:second) - mtime >= @temp_seconds
      {:error, _} -> false
    end
  end

  # `.<name>.etf.<pid>.<unique>.tmp` -> `<name>.etf`.
  defp temp_target(name) do
    case Regex.run(~r/\A\.([0-9a-f]+\.etf)\./, name) do
      [_, target] -> target
      nil -> nil
    end
  end

  defp scan(calls_dir) do
    case File.ls(calls_dir) do
      {:ok, names} ->
        for name <- Enum.sort(names), Path.extname(name) == ".etf", not hidden?(name) do
          path = Path.join(calls_dir, name)
          {path, read(path)}
        end

      {:error, _} ->
        []
    end
  end

  defp hidden?(name), do: String.starts_with?(name, ".")

  # Not `:safe`: records hold the project's and its dependencies' module and function atoms, which a
  # fresh VM has not loaded. Records are written only by this package under `_build/`, so they are
  # trusted as `.beam` files there are; their shape is still checked, and a record must sit under its
  # own file's name.
  defp read(path) do
    with {:ok, binary} <- File.read(path),
         record when is_map(record) <- decode(binary),
         true <- record?(record),
         true <- Path.basename(path) == Path.basename(record_path("", record.file)) do
      {:ok, record}
    else
      _ -> :invalid
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :corrupt
  end

  defp record?(record) do
    Enum.sort(Map.keys(record)) == @record_keys and is_binary(record.file) and
      is_binary(record.sha256) and is_binary(record.version) and is_boolean(record.complete) and
      string_list?(record.errors) and
      is_list(record.calls) and Enum.all?(record.calls, &call?/1)
  end

  defp string_list?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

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
