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
  #       compiled_at: when the record was written,
  #       complete: true | false | :rescued,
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
  # `compiled_at` (`System.os_time/0`) tells one compile of a file from the next, for a reader that keeps
  # the one it saw last, and whether the record is of the compile that has just ended.
  #
  # `complete` is false when a module of the file failed to compile, so later calls may be missing. It
  # becomes `:rescued` once the compile has succeeded: the file rescues that failure, and there are no more
  # calls to have. The tracer does this at the end of the compile, or else the `:debt_tags` source after a
  # forced one. A compile that fails leaves no records, if Mix runs the whole `compile` task: after a
  # `compile.elixir` run directly, the tracer does not get the result.
  #
  # A record is current when `complete` is not false, it has no errors, its hash matches the file's
  # content and its version the package's. Content, not mtime, decides, so a CI cache restored with reset
  # mtimes stays current.
  #
  # `DebtCeiling.Calls.Paths` says where the records and the root are.

  alias DebtCeiling.AtomicFile
  alias DebtCeiling.Calls.Shape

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
          compiled_at: integer(),
          complete: boolean() | :rescued,
          calls: [call()],
          errors: [String.t()]
        }

  # Every module calls these, and the compiler adds calls to them of its own.
  @compiler_modules [Kernel, Kernel.SpecialForms, Module]

  @type stale_reason :: :missing | :outdated | :errors | :incomplete

  # The package's own version, fixed when it is compiled: a record written by another version may
  # hold calls of another shape.
  @version Mix.Project.config()[:version]

  # How long `await/3` waits: `@attempts` times `@pause` ms.
  @attempts 15
  @pause 20

  # A temporary file younger than this may belong to a compile still running.
  @temp_seconds 60

  @doc false
  @spec version() :: String.t()
  def version, do: @version

  @doc false
  # Whether calls to `module` are left out of the records, as the compiler's own.
  @spec compiler_module?(module()) :: boolean()
  def compiler_module?(module) when module in @compiler_modules, do: true
  def compiler_module?(module), do: String.starts_with?(Atom.to_string(module), "elixir_")

  @doc false
  # Lower-case hex SHA-256 of a file's content.
  @spec hash(iodata()) :: String.t()
  def hash(content), do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  @doc false
  @spec record_path(Path.t(), String.t()) :: Path.t()
  def record_path(calls_dir, rel), do: Path.join(calls_dir, hash(rel) <> ".etf")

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
  # The records of `files` (relative to `root`), by file, and the files whose record is not current, as
  # `stale/3` gives them: both from reading each record once. A stale file's record is among them unless
  # it is `:missing`.
  @spec load(Path.t(), [String.t()], Path.t()) ::
          {%{String.t() => t()}, [{String.t(), stale_reason()}]}
  def load(root, files, calls_dir) do
    {records, stale} =
      for rel <- files, reduce: {[], []} do
        {records, stale} ->
          case read(record_path(calls_dir, rel)) do
            {:ok, record} ->
              reason = stale_reason(record, root)
              {[{rel, record} | records], if(reason, do: [{rel, reason} | stale], else: stale)}

            :invalid ->
              {records, [{rel, :missing} | stale]}
          end
      end

    {Map.new(records), Enum.sort(stale)}
  end

  @doc false
  # `load/3` for files whose record is missing but may still be being written (see `stale/3`): looks
  # again for a short while, until every file has a record.
  @spec await(Path.t(), [String.t()], Path.t()) ::
          {%{String.t() => t()}, [{String.t(), stale_reason()}]}
  def await(root, files, calls_dir), do: await(root, files, calls_dir, @attempts)

  defp await(_root, [], _calls_dir, _attempts), do: {%{}, []}
  defp await(_root, files, _calls_dir, 0), do: {%{}, Enum.map(files, &{&1, :missing})}

  defp await(root, files, calls_dir, attempts) do
    Process.sleep(@pause)
    {records, stale} = load(root, files, calls_dir)
    {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
    {late, still} = await(root, Enum.map(missing, &elem(&1, 0)), calls_dir, attempts - 1)
    {Map.merge(records, late), Enum.sort(other ++ still)}
  end

  @doc false
  # Removes the records of `files` (relative to the root).
  @spec delete(Path.t(), [String.t()]) :: :ok
  def delete(calls_dir, files), do: Enum.each(files, &File.rm(record_path(calls_dir, &1)))

  @doc false
  # The files (relative to `root`, as `DebtCeiling.Files` lists them) without a current record, sorted,
  # each with the reason:
  #
  #   * `:missing`: no readable record;
  #   * `:outdated`: the record is of other content (or the file cannot be read) or was written by
  #     another package version;
  #   * `:errors`: the record is of this content, but the tracer failed on some of its calls (the
  #     record's `errors`), which are therefore not in it. Compiling the file again gives the same;
  #   * `:incomplete`: the record is of this content, but a module of the file failed to compile, and it is
  #     not known (`:rescued`) whether that failed the compile too.
  #
  # The parallel compiler can count a file as done before the file's `:stop` event, which writes the
  # record. The tracer waits for it at the end of a whole `compile`, for a second at most, but not when
  # `compile.elixir` is run directly. Straight after a compile in the same VM a record may thus still be
  # missing for a moment: callers should check again (`await/3`) before they act on `:missing`.
  @spec stale(Path.t(), [String.t()], Path.t()) :: [{String.t(), stale_reason()}]
  def stale(root, files, calls_dir), do: root |> load(files, calls_dir) |> elem(1)

  defp stale_reason(record, root) do
    cond do
      not matches?(record, root) -> :outdated
      record.errors != [] -> :errors
      record.complete == false -> :incomplete
      true -> nil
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
         record = decode(binary),
         true <- Shape.record?(record),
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
end
