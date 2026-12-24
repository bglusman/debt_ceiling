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
  #       modules: [module],
  #       calls: [call],
  #       errors: [String.t()]
  #     }
  #
  # `modules` are the modules the file defined when it was compiled. A record whose module has no `.beam`
  # in the app's ebin (`load/4` is given where it is) is not current: the build lost it, and Mix would not
  # compile the file again by itself.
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
  # content and its format and version are this package's. Content, not mtime, decides, so a CI cache restored with reset
  # mtimes stays current.
  #
  # A project has hundreds of calls for each one of tagged code, and to decode them all is most of the work of
  # a compile in which nothing changed. So a record's file has its calls packed, as a binary, with the list
  # of what they call beside it: an outline (`outlines/3`), whose calls only `expand/1` decodes.
  #
  # `DebtCeiling.Calls.Paths` says where the records and the root are.

  alias DebtCeiling.{AtomicFile, ManyFiles}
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
          modules: [module()],
          calls: [call()],
          errors: [String.t()]
        }

  @typedoc "A record with its calls packed, and what they call, each once."
  @type outline :: %{
          file: String.t(),
          sha256: String.t(),
          version: String.t(),
          compiled_at: integer(),
          complete: boolean() | :rescued,
          modules: [module()],
          callees: [callee()],
          calls: binary(),
          errors: [String.t()]
        }

  # Every module calls these, and the compiler adds calls to them of its own.
  @compiler_modules [Kernel, Kernel.SpecialForms, Module]

  @type stale_reason :: :missing | :outdated | :errors | :incomplete

  # What a record's file has: `{@tag, @format, version, outline}`. A record of another version or format may
  # hold calls of another shape, or lack some, so nothing else of it is read. Change the format whenever a
  # record's shape or meaning changes (3: calls of `apply/3` and `Function.capture/3` with literal arguments, of
  # kind `:apply` and `:capture`; a record of format 2 lacks them). The version is the package's own, fixed when it is compiled.
  @tag :debt_ceiling_calls
  @format 3
  @version Mix.Project.config()[:version]

  # How long `await/2` waits: `@attempts` times `@pause` ms.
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
  # What to do about an error a record holds: most are the tracer's bug; a module compiled without debug info
  # is the project's to change, and says how.
  @spec error_advice(String.t()) :: String.t()
  def error_advice(error) do
    if String.contains?(error, "has no debug info"),
      do:
        "Compile with debug info, which Mix does by default (no `debug_info: false` in " <>
          "`elixirc_options` or `@compile`), or leave the file out of the rule's paths.",
      else:
        "This is a bug in debt_ceiling: please report it at " <>
          "https://github.com/bglusman/debt_ceiling/issues."
  end

  @doc false
  # What to say of the errors the records of several files hold (`errors` is one list for each file): the
  # first error, and every module that lacks debug info (up to ten of them), so that a project mends them in
  # one go and not one compile at a time; and the advice for what is shown.
  @spec describe_errors([[String.t()]]) :: {String.t(), String.t()}
  def describe_errors(errors) do
    all = errors |> Enum.concat() |> Enum.uniq()
    {no_debug, others} = Enum.split_with(all, &String.contains?(&1, "has no debug info"))
    shown = no_debug ++ Enum.take(others, 1)

    {DebtCeiling.Words.some(shown, 10),
     shown |> Enum.map(&error_advice/1) |> Enum.uniq() |> Enum.join(" ")}
  end

  @doc false
  # Lower-case hex SHA-256 of a file's content.
  @spec hash(iodata()) :: String.t()
  def hash(content), do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  @doc false
  @spec record_path(Path.t(), String.t()) :: Path.t()
  def record_path(calls_dir, rel), do: Path.join(calls_dir, hash(rel) <> ".etf")

  @doc false
  # Writes a record through `AtomicFile`, creating the directory when it is not there. Every compiled file
  # has one written while the others compile: looking for the directory each time took more time than all
  # else the tracer does.
  @spec write(Path.t(), t()) :: :ok | {:error, String.t()}
  def write(calls_dir, %{file: rel} = record) do
    path = record_path(calls_dir, rel)
    binary = :erlang.term_to_binary({@tag, @format, record.version, pack(record)})

    written =
      with {:error, _no_directory} <- AtomicFile.write(path, binary),
           :ok <- mkdir(calls_dir),
           do: AtomicFile.write(path, binary)

    with {:error, reason} <- written, do: {:error, "cannot write #{path}: #{reason}"}
  end

  # The calls apart from the rest, so that a run decodes only those of the files that call tagged code.
  # Level 1 makes a record about an eighth of its size, in the time that it saves on writing.
  defp pack(%{calls: calls} = record) do
    record
    |> Map.put(:callees, callees(record))
    |> Map.put(:calls, :erlang.term_to_binary(calls, compressed: 1))
  end

  @doc false
  # What the calls of a record or an outline call, each once.
  @spec callees(t() | outline()) :: [callee()]
  def callees(%{callees: callees}), do: callees
  def callees(%{calls: calls}), do: for(%{callee: callee} <- calls, uniq: true, do: callee)

  @doc false
  # The modules that the calls of these records or outlines are into.
  @spec called_modules([t() | outline()]) :: [module()]
  def called_modules(records) do
    for record <- records, callee <- callees(record), uniq: true, do: elem(callee, 0)
  end

  @doc false
  # The record of an outline; `:invalid` when its calls are not what this version writes.
  @spec expand(outline()) :: {:ok, t()} | :invalid
  def expand(%{calls: packed} = outline) do
    record = outline |> Map.delete(:callees) |> Map.put(:calls, decode(packed))
    if Shape.record?(record), do: {:ok, record}, else: :invalid
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, to_string(:file.format_error(reason))}
    end
  end

  @doc false
  # Every readable, well-formed record in the directory, by file. Anything else (a corrupt or
  # misplaced record, one of another version) is left out, so the file it belonged to reads as stale. Records
  # of other content and incomplete ones are included: `load/4` tells them apart.
  @spec read_all(Path.t()) :: %{String.t() => t()}
  def read_all(calls_dir) do
    for {_path, {:ok, outline}} <- scan(calls_dir),
        {:ok, record} <- [expand(outline)],
        into: %{},
        do: {record.file, record}
  end

  @doc false
  # The records of `files` (relative to `root`), by file, and the files whose record is not current,
  # sorted, each with the reason; both from reading each record once. A stale file's record is among the
  # records unless it is `:missing`, or `:outdated` because another version of the package wrote it.
  # `ebin`, when given, is the directory of the `.beam` files of the files' modules.
  #
  #   * `:missing`: no readable record;
  #   * `:outdated`: the record is of other content (or the file cannot be read), or another version of the
  #     package wrote it, which only compiling the file again changes;
  #   * `:errors`: the record is of this content, but the tracer failed on some of its calls (the
  #     record's `errors`), which are therefore not in it. Compiling the file again gives the same;
  #   * `:incomplete`: the record is of this content, but a module of the file failed to compile, and it is
  #     not known (`:rescued`) whether that failed the compile too.
  #
  # The parallel compiler can count a file as done before the file's `:stop` event, which writes the
  # record. The tracer waits for it at the end of a whole `compile`, for a second at most, but not when
  # `compile.elixir` is run directly. Straight after a compile in the same VM a record may thus still be
  # missing for a moment: callers should check again (`await/2`) before they act on `:missing`.

  @spec load(Path.t(), [String.t()], Path.t(), Path.t() | nil) ::
          {%{String.t() => t()}, [{String.t(), stale_reason()}]}
  def load(root, files, calls_dir, ebin \\ nil), do: load(root, files, calls_dir, ebin, &expand/1)

  @doc false
  # `load/3` with the calls still packed. Those that `expand/1` cannot read are not among the stale ones.
  @spec outlines(Path.t(), [String.t()], Path.t(), Path.t() | nil) ::
          {%{String.t() => outline()}, [{String.t(), stale_reason()}]}
  def outlines(root, files, calls_dir, ebin \\ nil),
    do: load(root, files, calls_dir, ebin, &{:ok, &1})

  defp load(root, files, calls_dir, ebin, unpack) do
    beams = beams(ebin)

    loaded =
      ManyFiles.map(files, fn rel ->
        with {:ok, outline} <- read(record_path(calls_dir, rel)),
             {:ok, record} <- unpack.(outline) do
          {rel, record, stale_reason(record, root, beams)}
        else
          :outdated -> {rel, nil, :outdated}
          :invalid -> {rel, nil, :missing}
        end
      end)

    {for({rel, record, _reason} when record != nil <- loaded, into: %{}, do: {rel, record}),
     Enum.sort(for {rel, _record, reason} when reason != nil <- loaded, do: {rel, reason})}
  end

  @doc false
  # What `load` (`load/3` or `outlines/3`) gives for files whose record is missing but may still be being
  # written (see `load/4`): looks again for a short while, until every file has a record.
  @spec await([String.t()], ([String.t()] -> {%{String.t() => record}, stale})) ::
          {%{String.t() => record}, stale}
        when record: t() | outline(), stale: [{String.t(), stale_reason()}]
  def await(files, load), do: await(files, load, @attempts)

  defp await([], _load, _attempts), do: {%{}, []}
  defp await(files, _load, 0), do: {%{}, Enum.map(files, &{&1, :missing})}

  defp await(files, load, attempts) do
    Process.sleep(@pause)
    {records, stale} = load.(files)
    {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
    {late, still} = await(Enum.map(missing, &elem(&1, 0)), load, attempts - 1)
    {Map.merge(records, late), Enum.sort(other ++ still)}
  end

  @doc false
  # Removes the records of `files` (relative to the root).
  @spec delete(Path.t(), [String.t()]) :: :ok
  def delete(calls_dir, files), do: Enum.each(files, &File.rm(record_path(calls_dir, &1)))

  # The `.beam` files in the ebin, by name; `nil` when it is not asked for.
  defp beams(nil), do: nil

  defp beams(ebin) do
    case File.ls(ebin) do
      {:ok, names} -> MapSet.new(names)
      {:error, _} -> MapSet.new()
    end
  end

  defp stale_reason(record, root, beams) do
    cond do
      not matches?(record, root) -> :outdated
      beam_lost?(record, beams) -> :outdated
      record.errors != [] -> :errors
      record.complete == false -> :incomplete
      true -> nil
    end
  end

  defp beam_lost?(_record, nil), do: false

  defp beam_lost?(%{modules: modules}, beams),
    do: Enum.any?(modules, &((Atom.to_string(&1) <> ".beam") not in beams))

  defp matches?(record, root) do
    case ManyFiles.read(Path.join(root, record.file)) do
      {:ok, content} -> record.sha256 == hash(content)
      {:error, _} -> false
    end
  end

  @doc false
  # Removes the records of files no longer under `root`, corrupt records and temporary files left by
  # an interrupted write (a minute old or more); returns the files whose records went, sorted. Other
  # files are left alone, and records of another version, which do not say whose they are.
  @spec prune(Path.t(), Path.t()) :: [String.t()]
  def prune(root, calls_dir) do
    temps = temp_files(calls_dir)
    Enum.each(temps, &File.rm/1)

    calls_dir
    |> scan()
    |> Enum.flat_map(fn
      {path, {:ok, outline}} ->
        if File.regular?(Path.join(root, outline.file)),
          do: [],
          else: [remove(path, outline.file)]

      {path, :invalid} ->
        _ = File.rm(path)
        []

      {_path, :outdated} ->
        []
    end)
    |> Enum.sort()
  end

  @doc false
  # Removes the records that this version cannot read, corrupt or of another version, whatever file they are
  # of. Only files with a record's name go.
  @spec delete_unreadable(Path.t()) :: :ok
  def delete_unreadable(calls_dir) do
    for {path, unreadable} when unreadable in [:invalid, :outdated] <- scan(calls_dir),
        Path.basename(path) =~ ~r/\A[0-9a-f]{64}\.etf\z/,
        do: File.rm(path)

    :ok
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
    with {:ok, binary} <- ManyFiles.read(path),
         {@tag, @format, @version, outline} <- decode(binary),
         true <- Shape.outline?(outline),
         true <- Path.basename(path) == Path.basename(record_path("", outline.file)) do
      {:ok, outline}
    else
      {@tag, _format, _version, _outline} -> :outdated
      _ -> :invalid
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :corrupt
  end
end
