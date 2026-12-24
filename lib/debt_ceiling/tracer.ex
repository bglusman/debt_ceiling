defmodule DebtCeiling.Tracer do
  @moduledoc """
  A compiler tracer that records, for every compiled source file, the calls the compiler resolved,
  so that the `:debt_ceiling` compiler can count the call sites of code tagged as debt.

  Add it, with the compiler, only in the environments the dependency is installed in (an unguarded
  entry breaks `MIX_ENV=prod mix compile`):

      compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
      elixirc_options: [
        tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])
      ]

  It records remote and imported function and macro calls (captures, `use` and calls a macro
  expands into included), imports, and struct expansions inside functions, each with its caller
  (the module's function, or the module body) and line. Calls a macro generates with
  `generated: true` or `location: :keep` are marked as such. It ignores the `behaviour_info/1` call
  `@behaviour` makes, structs named in typespecs, and calls to `Kernel`, `Kernel.SpecialForms`,
  `Module` and the compiler's own `:elixir_*` modules.

  `apply/3` (also `Kernel.apply/3` and `:erlang.apply/3`) and `Function.capture/3` are recorded, as
  calls of kind `:apply` and `:capture`, when the module, the function and the argument list (or arity)
  are literal. The compiler only says that they were called, so the module's debug info is read once it
  is compiled, and only if one was seen in it. A module without debug info is noted as an error in the
  record, which makes it not current.

  It does not see:

    * dynamic calls whose module, function or argument list is a variable or an expression, in a
      module body, or (Elixir 1.18.0 to 1.18.3) an `apply/3` that a macro writes in a module with no other;
    * structs in module-body code (`@default %MyStruct{}`);
    * calls in a module made with `Module.create/3`, unless it is given `__ENV__` (or another
      `Macro.Env`) in the process that is compiling the file; in a process spawned while a file
      compiles (`Task.async/1`) they are never seen;
    * calls in code compiled while a file compiles without that file's name
      (`Code.compile_string/1`).

  A call belongs to the file being compiled, also when its code is located in another one: a
  template embedded with `@file`, or a function a macro defines with `location: :keep`. Such a call
  also keeps the file and line it is located at.

  A template that has the same size and modification time as the one a restored cache of `_build` was
  built from is not seen as changed: Mix does not compile the file that embeds it again, so run
  `mix compile --force` once.

  Each file's calls are written when the file finishes compiling, to
  `_build/<env>/debt_ceiling/calls/`, with the file's SHA-256 and the package version, so a stale
  record is found by content rather than by mtime. The previous record is removed when the file
  starts compiling. When Mix runs the whole `compile` task, and not only `compile.elixir`, one that
  fails leaves no record of the files it compiled, and in one that succeeds the record of a file that
  rescues the failure of one of its own modules is marked as such. That takes one callback for the
  compile, not one for each file; `compile.elixir` run on its own, as a code reloader does, leaves
  nothing in Mix and judges nothing: what it records stays as written. Paths are relative to the project
  root (the umbrella's in an umbrella); files outside it are not recorded. The tracer never raises
  into the compiler: an internal error drops the event and is noted in the record, and without a Mix
  project it records nothing.
  """

  alias DebtCeiling.{Calls, ManyFiles}
  alias DebtCeiling.Calls.{Literal, Paths}

  @call_events [:remote_function, :imported_function, :remote_macro, :imported_macro]
  @imported_events [:imported_function, :imported_macro]
  @max_errors 10

  # The calls that take a module, a function and its arguments or arity as values. The event only says
  # one was made; what it was made with is read from the module's debug info once it is compiled.
  @dynamic %{
    {Kernel, :apply, 3} => :apply,
    {:erlang, :apply, 3} => :apply,
    {Function, :capture, 3} => :capture
  }

  # The process dictionary holds a stack with one state per file this process is compiling, the
  # innermost first (code evaluated while a file compiles may start another). Events go to the
  # innermost file, never to `env.file`, which `@file` and `location: :keep` change. A file that is
  # not recorded has `nil` on the stack, so that every `:stop` pops its own `:start`.
  @stack {__MODULE__, :files}

  @doc false
  @spec trace(tuple() | atom(), Macro.Env.t()) :: :ok
  def trace(event, env) do
    handle(event, env)
    :ok
  catch
    kind, reason ->
      note_error(event, kind, reason)
      :ok
  end

  defp handle(:start, %Macro.Env{file: file}) do
    Process.put(@stack, [nil | stack()])
    put_current(start(file))
  end

  defp handle(:stop, _env) do
    case stack() do
      [state | rest] ->
        Process.put(@stack, rest)
        stop(state, rest)

      [] ->
        :ok
    end
  end

  # Every module that opens and compiles completely is reported by both events, so a difference at
  # the file's `:stop` means that a module failed.
  defp handle(:defmodule, _env), do: count_open(1)

  defp handle({:on_module, bytecode, _ignore}, env) do
    literal_calls(env.module, bytecode)
    finished(env.module)
  end

  defp handle({kind, meta, module, fun, arity}, env) when kind in @call_events do
    if dynamic = @dynamic[{module, fun, arity}], do: see(env, kind, meta, dynamic)

    cond do
      fun == :behaviour_info and arity == 1 -> :ok
      env.function == {:__info__, 1} -> :ok
      true -> add(env, kind, meta, {module, fun, arity})
    end
  end

  defp handle({:import, meta, module, _opts}, env), do: add(env, :import, meta, {module, :import})

  # With no enclosing function, a struct expansion comes from a typespec (or a module attribute).
  defp handle({:struct_expansion, _meta, _module, _keys}, %Macro.Env{function: nil}), do: :ok

  defp handle({:struct_expansion, meta, module, _keys}, env),
    do: add(env, :struct_expansion, meta, {module, :struct})

  defp handle(_event, _env), do: :ok

  # The old record goes first, so an interrupted compile or a failed write never leaves one behind.
  #
  # The hash is taken here, just after the compiler read the file. A save between the two gives a
  # record of the old calls under the new content's hash; Mix sees the newer mtime and compiles the
  # file again next time, which replaces the record.
  defp start(file) do
    root = Paths.root()

    with dir when is_binary(dir) <- Paths.calls_dir(),
         {:ok, rel} <- Paths.relative(file, root),
         _ = File.rm(Calls.record_path(dir, rel)),
         shared = after_compile(root, dir, rel),
         {:ok, content} <- ManyFiles.read(file) do
      %{
        shared: shared,
        file: file,
        root: root,
        dir: dir,
        rel: rel,
        sha256: Calls.hash(content),
        open: 0,
        sites: %{},
        modules: [],
        count: 0,
        events: [],
        errors: []
      }
    else
      _ -> nil
    end
  end

  # What the callback of a compile and the `:stop` event of each of its files tell each other, in an
  # `:atomics` of the file: the result of the compile (`result/1`), 1 once the event is over, and 1 before
  # that if the record is not complete. Almost every record is, so that the callback, which goes through
  # the files one after the other, need not read them all again.
  @result 1
  @stopped 2
  @incomplete 3

  # For how long the callback of a compile waits, in all.
  @wait_ms 1_000

  # Only the result of the whole compile says what a record is worth, and Mix gives it to a callback it
  # runs once `compile.elixir` returns, in a `compile`. So the files of a `compile` are written down as they
  # start, with one callback for all of them. Files compiled by `compile.elixir` on its own, as a code
  # reloader does, are not: no callback of theirs would ever run, they would pile up in Mix, and the next
  # `compile` would run them with its own result, which is not theirs (it could fail, and take the records
  # of files that compiled well).
  #
  # Each run of the parallel compiler has a process of its own that runs it, and the files are in a table of
  # the whole VM by that process. The table's owner never ends: records are written in processes that do.
  @table Module.concat(__MODULE__, Registry)

  # A whole compile that has ended is not waited for by anyone after this many seconds: its callback
  # would have run.
  @stale_seconds 60

  # The compile can be over before the file's `:stop` event has written the record, and Mix may end the VM
  # right after the callback. So the callback waits for that event, but not for long. The result is kept
  # where a record that comes later still finds it: whichever comes last, the callback or the record,
  # settles it.
  defp after_compile(root, dir, rel) do
    shared = :atomics.new(3, [])
    if Paths.mix_project?(), do: enroll(shared, root, dir, rel)
    shared
  end

  defp enroll(shared, root, dir, rel) do
    with run when is_pid(run) <- compiler(),
         table = table(),
         true <- whole_compile?(table, run) do
      :ets.insert(table, {{:file, run, rel}, self(), shared, root, dir})
    end

    :ok
  end

  # The process that runs the parallel compiler, whose workers compile the files. It is new for each run.
  defp compiler do
    case :erlang.get(:elixir_compiler_info) do
      {run, _file} when is_pid(run) -> run
      _ -> nil
    end
  end

  # Whether the run is part of `mix compile`, which gives the callback its result. Many files start at once:
  # each may find out, and one registers the callback.
  defp whole_compile?(table, run) do
    case :ets.lookup(table, {:run, run}) do
      [{_run, whole?, _at}] ->
        whole?

      [] ->
        whole? = in_whole_compile?(run)

        if :ets.insert_new(table, {{:run, run}, whole?, System.monotonic_time(:second)}) do
          forget_dead(table)
          if whole?, do: Mix.Task.Compiler.after_compiler(:elixir, &finish(table, run, &1))
        end

        whole?
    end
  end

  # The stack of the process that runs the compile, or of the one that started it (Mix runs the parallel
  # compiler in a process of its own), has the task that runs the callbacks if this is a whole compile. The
  # depth of a stack trace is limited, a backtrace is not.
  #
  # Only what is seen to be a direct run is left alone. When a stack cannot be read (the process is gone,
  # or the VM is older than OTP 25, which does not say who started a process), the run is enrolled as if
  # it were a whole compile: at worst a callback is left in Mix for a direct run, and the next whole
  # compile settles its records, which costs a recompile. Leaving a whole compile out would let a failed
  # one keep its records.
  defp in_whole_compile?(run), do: compile_kind(run) != :direct

  @doc false
  # `:whole` when the run is part of `mix compile`, `:direct` when it is seen not to be, `:unknown` when
  # that cannot be seen. `info` is `Process.info/2`.
  @spec compile_kind(pid(), (pid(), atom() -> term())) :: :whole | :direct | :unknown
  def compile_kind(run, info \\ &Process.info/2) do
    run_stack = backtrace(info, run)

    starter =
      case safe_info(info, run, :parent) do
        {:parent, pid} when is_pid(pid) -> backtrace(info, pid)
        _ -> nil
      end

    cond do
      Enum.any?([run_stack, starter], &(is_binary(&1) and compile_all?(&1))) -> :whole
      is_binary(run_stack) and is_binary(starter) -> :direct
      true -> :unknown
    end
  end

  defp compile_all?(trace), do: :binary.match(trace, "Mix.Tasks.Compile.All") != :nomatch

  defp backtrace(info, pid) do
    case safe_info(info, pid, :backtrace) do
      {:backtrace, trace} when is_binary(trace) -> trace
      _ -> nil
    end
  end

  defp safe_info(info, pid, key) do
    info.(pid, key)
  rescue
    _ -> nil
  end

  # What runs that never ended, or are not waited for, left: the direct ones, once they are over, and the
  # others a while after they are over. The callback of a whole compile runs after its process has ended
  # (Mix writes its manifest in between), however long the compile took, so it is the time since the run
  # was last seen alive that counts, not the time it started; `{:ended, run}` has the first time it was
  # seen over.
  @doc false
  @spec forget_dead(atom() | :ets.tid(), integer()) :: :ok
  def forget_dead(table, now \\ System.monotonic_time(:second)) do
    for [run, whole?] <- :ets.match(table, {{:run, :"$1"}, :"$2", :_}), not Process.alive?(run) do
      :ets.insert_new(table, {{:ended, run}, now})
      [{_key, ended}] = :ets.lookup(table, {:ended, run})

      if not whole? or now - ended > @stale_seconds do
        :ets.delete(table, {:run, run})
        :ets.delete(table, {:ended, run})
        :ets.match_delete(table, {{:file, run, :_}, :_, :_, :_, :_})
      end
    end

    :ok
  end

  # The table, made by a process of its own when it is not there. Two may try at once; one wins.
  defp table do
    case :ets.whereis(@table) do
      :undefined ->
        caller = self()
        ref = make_ref()

        spawn(fn ->
          made? =
            try do
              :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
              true
            rescue
              ArgumentError -> false
            end

          send(caller, {ref, :made})
          if made?, do: Process.sleep(:infinity)
        end)

        receive do
          {^ref, :made} -> @table
        after
          5_000 -> @table
        end

      _ ->
        @table
    end
  end

  # The callback of a compile: the result is the same for each of its files.
  defp finish(table, run, compiled) do
    :ets.delete(table, {:run, run})
    :ets.delete(table, {:ended, run})
    files = :ets.match_object(table, {{:file, run, :_}, :_, :_, :_, :_})
    :ets.match_delete(table, {{:file, run, :_}, :_, :_, :_, :_})

    if files != [] do
      result = result(compiled)
      for {_key, _worker, shared, _root, _dir} <- files, do: :atomics.put(shared, @result, result)

      deadline =
        System.monotonic_time() + System.convert_time_unit(@wait_ms, :millisecond, :native)

      for {{:file, _run, rel}, worker, shared, root, dir} <- files do
        await_stop(shared, worker, deadline)
        settle(shared, root, dir, rel)
      end
    end

    compiled
  end

  # Until the file's `:stop` event is over, or the process that compiled the file, without which no record
  # comes.
  defp await_stop(shared, worker, deadline) do
    if not stopped?(shared, worker) and System.monotonic_time() < deadline do
      Process.sleep(1)
      await_stop(shared, worker, deadline)
    end
  end

  # A callback cannot wait for its own process.
  defp stopped?(shared, worker),
    do: :atomics.get(shared, @stopped) == 1 or worker == self() or not Process.alive?(worker)

  @not_known 0
  @failed -1

  # `@failed`, or the time in seconds at which the compile that succeeded started. With `:noop` nothing was
  # compiled: the callback is left from a compile that did not run it.
  #
  # With `--warnings-as-errors`, Elixir 1.18 and later save the compile, so that the next one has nothing
  # to do, and then return an error with nothing but warnings. Its records are as good as any.
  defp result({:noop, _diagnostics}), do: @not_known
  defp result({:ok, _diagnostics}), do: started()

  defp result({:error, diagnostics}) do
    if diagnostics != [] and Enum.all?(diagnostics, &(&1.severity != :error)),
      do: started(),
      else: @failed
  end

  # Mix gives its manifest the time at which the compile started.
  defp started do
    times =
      for manifest <- Mix.Tasks.Compile.Elixir.manifests(),
          {:ok, %File.Stat{mtime: mtime}} <- [ManyFiles.stat(manifest)],
          do: mtime

    Enum.max(times, fn -> @not_known end)
  end

  # A failed compile may have expanded a macro that is not there any more, and Mix does not always
  # compile the file again (1.17 and 1.18 do not when the cause is put back with its old mtime), so its
  # records go, complete or not. In one that succeeded, the file rescued the failure of its module, if the
  # record is of that compile. One written before it started stays incomplete, which costs a forced compile
  # at most.
  defp settle(shared, root, dir, rel) do
    case :atomics.get(shared, @result) do
      @not_known ->
        :ok

      @failed ->
        Calls.delete(dir, [rel])

      started ->
        with 1 <- :atomics.get(shared, @incomplete),
             {%{^rel => record}, [{^rel, :incomplete}]} <- Calls.load(root, [rel], dir),
             true <- System.convert_time_unit(record.compiled_at, :native, :second) >= started,
             do: Calls.write(dir, %{record | complete: :rescued})
    end
  end

  defp stop(nil, _rest), do: :ok

  # Code compiled under the name of a file still compiling (a macro calling `Code.compile_string/2`
  # with `__CALLER__.file`) is part of that file: its events join the file's own, and only the
  # outermost `:stop` writes the record. `rel` names the record, so a relative form of the name
  # matches too.
  defp stop(%{rel: rel} = state, rest) do
    case Enum.find_index(rest, &match?(%{rel: ^rel}, &1)) do
      nil ->
        write(state)

      index ->
        Process.put(@stack, List.update_at(rest, index, &merge(&1, state)))
        :atomics.put(state.shared, @stopped, 1)
    end
  end

  defp merge(outer, inner) do
    events = Enum.map(inner.events, &%{&1 | index: &1.index + outer.count})

    %{
      outer
      | open: outer.open + inner.open,
        modules: inner.modules ++ outer.modules,
        count: outer.count + inner.count,
        events: events ++ outer.events,
        errors: Enum.take(Enum.uniq(outer.errors ++ inner.errors), @max_errors)
    }
  end

  # A module still open here failed: the record misses its later calls, so it is not complete. A
  # failure outside any module (a `raise` at the top level, after complete modules) is not visible
  # here, but it fails the compile (`settle/4`).
  defp write(state) do
    if state.open != 0, do: :atomics.put(state.shared, @incomplete, 1)

    Calls.write(state.dir, %{
      file: state.rel,
      sha256: state.sha256,
      version: Calls.version(),
      compiled_at: System.os_time(),
      complete: state.open == 0,
      modules: state.modules |> Enum.uniq() |> Enum.sort(),
      calls: calls(state.events),
      errors: Enum.reverse(state.errors)
    })

    settle(state.shared, state.root, state.dir, state.rel)
    :atomics.put(state.shared, @stopped, 1)
  end

  defp stack, do: Process.get(@stack, [])

  defp current, do: List.first(stack())

  defp put_current(state), do: Process.put(@stack, [state | tl(stack())])

  defp count_open(change) do
    with %{open: open} = state <- current(), do: put_current(%{state | open: open + change})
  end

  # A module that compiled completely: it has a `.beam` (`Calls`).
  defp finished(module) do
    with %{open: open, modules: modules} = state <- current(),
         do: put_current(%{state | open: open - 1, modules: [module | modules]})
  end

  # A dynamic call in a function: its module is read when it is compiled (`literal_calls/2`), and its
  # events say where the call is written when that is not the file compiled. Code in a module body has no
  # definition to read, and stays uncounted.
  defp see(%Macro.Env{function: nil}, _kind, _meta, _dynamic), do: :ok

  defp see(env, _kind, meta, dynamic) do
    with %{sites: sites} = state <- current() do
      line = Keyword.get(meta, :line)
      key = {env.function, line, Keyword.get(meta, :column), dynamic}
      module_sites = Map.get(sites, env.module, %{})
      seen = %{at: at(env.file, line || env.line, state), via_macro: via_macro?(meta)}
      module_sites = Map.put_new(module_sites, key, seen)
      put_current(%{state | sites: Map.put(sites, env.module, module_sites)})
    end
  end

  defp via_macro?(meta),
    do: Keyword.get(meta, :generated) == true or Keyword.has_key?(meta, :keep)

  # The module is compiled: the dynamic calls in it are counted when their module, function and
  # arguments are literal. Only a module in which one was seen is read. Where the debug info cannot be
  # read, the record says so: a record that said nothing would pass for one without such calls.
  #
  # Elixir 1.18.0 to 1.18.3 report no event for an `apply/3` that a macro writes, so such a call is found in a module
  # that has another one, and then has no location of its own.
  defp literal_calls(module, bytecode) do
    with %{sites: %{^module => seen}} = state <- current() do
      put_current(%{state | sites: Map.delete(state.sites, module)})

      case Literal.read(module, bytecode) do
        {:ok, found} ->
          Enum.each(found, &add_literal(&1, seen))

        {:error, message} ->
          note("#{inspect(module)} uses apply/3 or Function.capture/3, and #{message}")
      end
    end
  end

  defp add_literal(%{site: {_fun, line, column, _kind}} = found, seen) do
    line = line || 0

    with %{count: count, events: events} = state <- current(),
         false <- Calls.compiler_module?(elem(found.callee, 0)) do
      where = Map.get(seen, found.site, %{at: nil, via_macro: found.via_macro})

      event = %{
        index: count,
        caller: found.caller,
        callee: found.callee,
        line: line,
        column: column,
        at: where.at,
        kind: found.kind,
        via_macro: where.via_macro
      }

      put_current(%{state | count: count + 1, events: [event | events]})
    end
  end

  defp add(env, kind, meta, callee) do
    with %{count: count, events: events} = state <- current(),
         false <- Calls.compiler_module?(elem(callee, 0)) do
      line = Keyword.get(meta, :line) || env.line

      event = %{
        index: count,
        caller: caller(env),
        callee: callee,
        line: line,
        column: Keyword.get(meta, :column),
        at: at(env.file, line, state),
        kind: kind,
        via_macro: Keyword.get(meta, :generated) == true or Keyword.has_key?(meta, :keep)
      }

      put_current(%{state | count: count + 1, events: [event | events]})
    end
  end

  # Where the code is located when that is not the file being compiled: relative to the root when
  # inside it, as given otherwise.
  defp at(file, _line, %{file: file}), do: nil

  defp at(file, line, %{root: root}) do
    case Paths.relative(file, root) do
      {:ok, rel} -> {rel, line}
      :error -> {file, line}
    end
  end

  defp caller(%Macro.Env{module: module, function: {fun, arity}}), do: {module, fun, arity}
  defp caller(%Macro.Env{module: module}), do: {module, :body}

  # Elixir may report one call site as both an imported and a remote event (1.17 does). Events of
  # one site (caller, callee, line, column and location) are split into the imported and the remote
  # ones and the larger group kept, so the pair counts once while a macro expanding into one call
  # twice keeps both. Most sites have no imported event, and are not grouped.
  defp calls(events) do
    {imported, remote} = Enum.split_with(events, &(&1.kind in @imported_events))
    imported_sites = MapSet.new(imported, &site/1)

    {twice, once} =
      if imported == [],
        do: {[], remote},
        else: Enum.split_with(remote, &(site(&1) in imported_sites))

    (once ++ larger_groups(imported, twice))
    |> Enum.sort_by(&{&1.line, &1.index})
    |> Enum.map(&call/1)
  end

  defp larger_groups(imported, remote) do
    remote = Enum.group_by(remote, &site/1)

    imported
    |> Enum.group_by(&site/1)
    |> Enum.flat_map(fn {site, imported} ->
      remote = Map.get(remote, site, [])
      if length(remote) > length(imported), do: remote, else: imported
    end)
  end

  defp site(event),
    do: {event.caller, event.callee, event.line, event.column, event.at, family(event.kind)}

  defp call(%{caller: caller, callee: callee, line: line, kind: kind, via_macro: macro?, at: at}) do
    call = %{caller: caller, callee: callee, line: line, kind: kind, via_macro: macro?}
    if at, do: Map.put(call, :at, at), else: call
  end

  defp family(kind) when kind in [:remote_function, :imported_function], do: :function
  defp family(kind) when kind in [:remote_macro, :imported_macro], do: :macro
  defp family(kind), do: kind

  defp note_error(event, kind, reason) do
    note(error_message(event, kind, reason))
  catch
    _kind, _reason -> :ok
  end

  defp note(message) do
    with %{errors: errors} = state <- current(),
         true <- length(errors) < @max_errors and message not in errors do
      put_current(%{state | errors: [message | errors]})
    end
  end

  defp error_message(event, kind, reason) do
    name = if is_tuple(event), do: elem(event, 0), else: event
    "#{inspect(name)}: " <> Exception.format_banner(kind, reason)
  end
end
