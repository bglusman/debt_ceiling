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
  expands into included), and struct expansions inside functions, each with its caller (the
  module's function, or the module body) and line. Calls a macro generates with `generated: true`
  or `location: :keep` are marked as such. It ignores the `behaviour_info/1` call `@behaviour`
  makes and structs named in typespecs. Dynamic calls (`apply/3`, a module in a variable) are not
  seen.

  Each file's calls are written when the file finishes compiling, to
  `_build/<env>/debt_ceiling/calls/`, with the file's SHA-256 and the package version, so a stale
  record is found by content rather than by mtime. Paths are relative to the project root (the
  umbrella's in an umbrella); files outside it are not recorded. The tracer never raises into the
  compiler: an internal error drops the event and is noted in the record, and without a Mix
  project it records nothing.
  """

  alias DebtCeiling.Calls

  @call_events [:remote_function, :imported_function, :remote_macro, :imported_macro]
  @max_errors 10

  @doc false
  @spec trace(tuple() | atom(), Macro.Env.t()) :: :ok
  def trace(event, env) do
    handle(event, env)
    :ok
  catch
    kind, reason ->
      note_error(event, env, kind, reason)
      :ok
  end

  defp handle(:start, %Macro.Env{file: file}) do
    with dir when is_binary(dir) <- Calls.calls_dir(),
         {:ok, rel} <- Calls.relative(file, Calls.root()),
         {:ok, content} <- File.read(file) do
      state = %{dir: dir, rel: rel, sha256: Calls.hash(content), count: 0, events: [], errors: []}
      Process.put(key(file), state)
    end
  end

  defp handle(:stop, %Macro.Env{file: file}) do
    case Process.delete(key(file)) do
      %{} = state ->
        Calls.write(state.dir, %{
          file: state.rel,
          sha256: state.sha256,
          version: Calls.version(),
          calls: calls(state.events),
          errors: Enum.reverse(state.errors)
        })

      nil ->
        :ok
    end
  end

  defp handle({kind, meta, module, fun, arity}, env) when kind in @call_events do
    cond do
      fun == :behaviour_info and arity == 1 -> :ok
      env.function == {:__info__, 1} -> :ok
      true -> add(env, kind, meta, {module, fun, arity})
    end
  end

  # With no enclosing function, a struct expansion comes from a typespec (or a module attribute).
  defp handle({:struct_expansion, _meta, _module, _keys}, %Macro.Env{function: nil}), do: :ok

  defp handle({:struct_expansion, meta, module, _keys}, env),
    do: add(env, :struct_expansion, meta, {module, :struct})

  defp handle(_event, _env), do: :ok

  defp add(%Macro.Env{file: file} = env, kind, meta, callee) do
    case Process.get(key(file)) do
      %{count: count, events: events} = state ->
        event = %{
          index: count,
          caller: caller(env),
          callee: callee,
          line: Keyword.get(meta, :line) || env.line,
          column: Keyword.get(meta, :column),
          kind: kind,
          via_macro: Keyword.get(meta, :generated) == true or Keyword.has_key?(meta, :keep)
        }

        Process.put(key(file), %{state | count: count + 1, events: [event | events]})

      nil ->
        :ok
    end
  end

  defp caller(%Macro.Env{module: module, function: {fun, arity}}), do: {module, fun, arity}
  defp caller(%Macro.Env{module: module}), do: {module, :body}

  # Elixir may report one call site as both an imported and a remote event. Events of one site
  # (caller, callee, line and column) are split into the imported and the remote ones and the
  # larger group kept, so the pair counts once while a macro expanding into one call twice keeps
  # both.
  defp calls(events) do
    events
    |> Enum.group_by(&{&1.caller, &1.callee, &1.line, &1.column, family(&1.kind)})
    |> Enum.flat_map(fn {_site, site_events} ->
      {imported, remote} = Enum.split_with(site_events, &(&1.kind in imported_events()))
      if length(remote) > length(imported), do: remote, else: imported
    end)
    |> Enum.sort_by(&{&1.line, &1.index})
    |> Enum.map(&Map.take(&1, [:caller, :callee, :line, :kind, :via_macro]))
  end

  defp imported_events, do: [:imported_function, :imported_macro]

  defp family(kind) when kind in [:remote_function, :imported_function], do: :function
  defp family(kind) when kind in [:remote_macro, :imported_macro], do: :macro
  defp family(kind), do: kind

  defp note_error(event, %Macro.Env{file: file}, kind, reason) do
    with %{errors: errors} = state <- Process.get(key(file)),
         message = error_message(event, kind, reason),
         true <- length(errors) < @max_errors and message not in errors do
      Process.put(key(file), %{state | errors: [message | errors]})
    end
  catch
    _kind, _reason -> :ok
  end

  defp note_error(_event, _env, _kind, _reason), do: :ok

  defp error_message(event, kind, reason) do
    name = if is_tuple(event), do: elem(event, 0), else: event
    "#{inspect(name)}: " <> Exception.format_banner(kind, reason)
  end

  defp key(file), do: {__MODULE__, file}
end
