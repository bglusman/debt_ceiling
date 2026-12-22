defmodule DebtCeiling.TracerTest do
  # Not async: the tracer is a global compiler option, its directories are application env, and the
  # fixture modules load under fixed names.
  use ExUnit.Case, async: false

  alias DebtCeiling.Calls
  alias DebtCeiling.Fixtures.Traced.{Caller, Second, Slow, Target, Waiting}
  alias DebtCeiling.Tracer

  @moduletag :tmp_dir

  @fixture Path.expand("../fixtures/traced_app", __DIR__)

  defmodule Probe do
    @moduledoc false
    # A second tracer that reports each file's `:start` and `:stop` (and the process it ran in) to
    # the test, to show the order the parallel compiler ran the files in.
    def trace(event, env) when event in [:start, :stop] do
      send(
        :persistent_term.get({__MODULE__, :test}),
        {:probe, event, Path.basename(env.file), self()}
      )

      :ok
    end

    def trace(_event, _env), do: :ok
  end

  setup %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    File.cp_r!(@fixture, project)
    calls = Path.join(dir, "calls")
    put_env(:root, project)
    put_env(:calls_dir, calls)
    %{project: project, calls: calls}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:debt_ceiling, key)
    Application.put_env(:debt_ceiling, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:debt_ceiling, key, value)
        :error -> Application.delete_env(:debt_ceiling, key)
      end
    end)
  end

  # Compiles the fixture files (relative to the copied project) with the tracer (and `extra`
  # tracers); the modules are unloaded and `out` leaves the code path when the test exits.
  defp compile!(ctx, files, extra \\ []) do
    out = Path.join(ctx.tmp_dir, "ebin")
    File.mkdir_p!(out)
    previous = Code.get_compiler_option(:tracers)
    Code.put_compiler_option(:tracers, [Tracer | extra])

    try do
      {:ok, modules, _diagnostics} =
        files
        |> Enum.map(&Path.join(ctx.project, &1))
        |> Kernel.ParallelCompiler.compile_to_path(out, return_diagnostics: true)

      # compile_to_path/3 may leave `out` on the code path, where the next compile would find the
      # modules again and warn that it redefines them.
      on_exit(fn ->
        Enum.each(modules, &unload/1)
        Code.delete_path(out)
      end)

      modules
    after
      Code.put_compiler_option(:tracers, previous)
    end
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
  end

  defp line_of(ctx, file, text) do
    ctx.project
    |> Path.join(file)
    |> File.read!()
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, text))
    |> Kernel.+(1)
  end

  defp calls_into(record, modules) do
    Enum.filter(record.calls, fn %{callee: callee} -> elem(callee, 0) in modules end)
  end

  defp call(caller, callee, line, kind, via_macro \\ false),
    do: %{caller: caller, callee: callee, line: line, kind: kind, via_macro: via_macro}

  defp sha256(path), do: Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  describe "compiling with the tracer" do
    test "records every kind of call, attributed to its caller and line", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])
      %{"lib/caller.ex" => record} = Calls.read_all(ctx.calls)
      line = &line_of(ctx, "lib/caller.ex", &1)
      fun = {Target, :fun, 1}

      expected = [
        call({Caller, :body}, {Target, :__using__, 1}, line.("use DebtCeiling"), :remote_macro),
        call({Caller, :used, 0}, fun, line.("use DebtCeiling"), :remote_function),
        call({Caller, :body}, fun, line.("@body"), :remote_function),
        call({Caller, :remote, 0}, fun, line.("def remote,"), :remote_function),
        call({Caller, :imported, 0}, fun, line.("def imported,"), :imported_function),
        call({Caller, :remote_capture, 0}, fun, line.("def remote_capture"), :remote_function),
        call(
          {Caller, :imported_capture, 0},
          fun,
          line.("def imported_capture"),
          :imported_function
        ),
        call(
          {Caller, :new_struct, 0},
          {Target, :struct},
          line.("def new_struct"),
          :struct_expansion
        ),
        call(
          {Caller, :remote_macro, 0},
          {Target, :mac, 1},
          line.("def remote_macro"),
          :remote_macro
        ),
        call({Caller, :remote_macro, 0}, fun, line.("def remote_macro"), :remote_function),
        call(
          {Caller, :imported_macro, 0},
          {Target, :mac, 1},
          line.("def imported_macro"),
          :imported_macro
        ),
        call({Caller, :imported_macro, 0}, fun, line.("def imported_macro"), :remote_function),
        call(
          {Caller, :default_args, 0},
          {Target, :defaults, 1},
          line.("def default_args"),
          :remote_function
        ),
        call({Caller, :kept, 0}, {Target, :kept, 1}, line.("def kept"), :remote_macro),
        call({Caller, :kept, 0}, fun, line.("def kept"), :remote_function, true),
        call(
          {Caller, :generated, 0},
          {Target, :generated, 1},
          line.("def generated"),
          :remote_macro
        ),
        call({Caller, :generated, 0}, fun, line.("def generated"), :remote_function, true),
        call({Second, :call, 0}, fun, line.("fun(9)"), :remote_function),
        call({Second.Nested, :call, 0}, fun, line.("fun(10)"), :remote_function)
      ]

      assert Enum.sort(calls_into(record, [Target])) == Enum.sort(expected)
      assert record.calls == Enum.sort_by(record.calls, & &1.line)
      assert record.errors == []
    end

    test "ignores @behaviour's behaviour_info/1 and structs named in typespecs", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])
      %{"lib/caller.ex" => record} = Calls.read_all(ctx.calls)
      spec_line = line_of(ctx, "lib/caller.ex", "@spec update")

      refute Enum.any?(record.calls, &match?(%{callee: {_, :behaviour_info, 1}}, &1))
      refute Enum.any?(record.calls, &match?(%{caller: {_, :__info__, 1}}, &1))
      refute Enum.any?(calls_into(record, [Target]), &(&1.line == spec_line))
      refute Enum.any?(calls_into(record, [Target]), &(&1.caller == {Caller, :update, 1}))
    end

    test "writes one record per file, with its content hash and the package version", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])
      records = Calls.read_all(ctx.calls)
      version = to_string(Application.spec(:debt_ceiling, :vsn))

      assert Map.keys(records) == ["lib/caller.ex", "lib/target.ex"]

      for {rel, record} <- records do
        assert record.file == rel
        assert record.sha256 == sha256(Path.join(ctx.project, rel))
        assert record.version == version
        assert File.exists?(Calls.record_path(ctx.calls, rel))
      end

      assert Calls.stale(ctx.project, ["lib/caller.ex", "lib/target.ex"], ctx.calls) == []
    end

    test "a file suspended by the parallel compiler keeps the calls from before the wait", ctx do
      :persistent_term.put({Probe, :test}, self())
      on_exit(fn -> :persistent_term.erase({Probe, :test}) end)

      compile!(ctx, ["suspend/waiting.ex", "suspend/slow.ex"], [Probe])

      events = collect_probe([])

      # waiting.ex started, waited for Slow while slow.ex ran to its end, then finished, in one
      # process throughout.
      assert [
               {:start, "waiting.ex", pid},
               {:start, "slow.ex", _},
               {:stop, "slow.ex", _},
               {:stop, "waiting.ex", pid}
             ] = events

      %{"suspend/waiting.ex" => record} = Calls.read_all(ctx.calls)
      line = &line_of(ctx, "suspend/waiting.ex", &1)

      assert call(
               {Waiting, :before_wait, 0},
               {String, :upcase, 1},
               line.("before_wait"),
               :remote_function
             ) in record.calls

      assert call(
               {Waiting, :body},
               {Slow, :__using__, 1},
               line.("use DebtCeiling"),
               :remote_macro
             ) in record.calls

      assert call(
               {Waiting, :after_wait, 0},
               {Slow, :fun, 1},
               line.("after_wait"),
               :remote_function
             ) in record.calls
    end

    test "skips files outside the root", ctx do
      put_env(:root, Path.join(ctx.project, "suspend"))
      compile!(ctx, ["lib/target.ex"])

      assert Calls.read_all(ctx.calls) == %{}
    end
  end

  defp collect_probe(events) do
    receive do
      {:probe, event, file, pid} -> collect_probe([{event, file, pid} | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  describe "trace/2 on its own" do
    setup ctx do
      file = Path.join(ctx.project, "lib/unit.ex")
      File.write!(file, "# traced by hand\n")
      env = %{__ENV__ | file: file, module: Unit, function: {:run, 0}, line: 1}
      %{unit_file: file, env: env}
    end

    defp record!(ctx), do: Map.fetch!(Calls.read_all(ctx.calls), "lib/unit.ex")

    test "records an imported and a remote event for one site once", ctx do
      env = ctx.env
      meta = [line: 3, column: 5]
      macro_meta = [line: 4]

      assert Tracer.trace(:start, env) == :ok
      assert Tracer.trace({:imported_function, meta, Target, :fun, 1}, env) == :ok
      assert Tracer.trace({:remote_function, meta, Target, :fun, 1}, env) == :ok
      # A macro expanding into the same call twice: two sites in one place, both kept.
      assert Tracer.trace({:remote_function, macro_meta, Target, :fun, 1}, env) == :ok
      assert Tracer.trace({:remote_function, macro_meta, Target, :fun, 1}, env) == :ok
      assert Tracer.trace(:stop, env) == :ok

      assert record!(ctx).calls == [
               call({Unit, :run, 0}, {Target, :fun, 1}, 3, :imported_function),
               call({Unit, :run, 0}, {Target, :fun, 1}, 4, :remote_function),
               call({Unit, :run, 0}, {Target, :fun, 1}, 4, :remote_function)
             ]
    end

    test "takes the line from the event, falling back to the environment's", ctx do
      env = %{ctx.env | function: nil, line: 7}

      Tracer.trace(:start, env)
      Tracer.trace({:remote_function, [line: 9], Target, :fun, 1}, env)
      Tracer.trace({:remote_function, [], Target, :fun, 1}, env)
      Tracer.trace(:stop, env)

      assert Enum.map(record!(ctx).calls, &{&1.caller, &1.line}) == [
               {{Unit, :body}, 7},
               {{Unit, :body}, 9}
             ]
    end

    test "never raises into the compiler: a failing event is dropped and noted", ctx do
      env = ctx.env

      assert Tracer.trace(:start, env) == :ok
      assert Tracer.trace({:remote_function, :not_a_keyword_list, Target, :fun, 1}, env) == :ok
      assert Tracer.trace({:remote_function, [line: 2], Target, :fun, 1}, env) == :ok
      assert Tracer.trace(:stop, env) == :ok

      record = record!(ctx)
      assert [%{line: 2}] = record.calls
      assert [error] = record.errors
      assert error =~ "remote_function"
    end

    test "ignores events of a file it did not see start, and events it does not record", ctx do
      env = ctx.env

      assert Tracer.trace({:remote_function, [line: 1], Target, :fun, 1}, env) == :ok
      assert Tracer.trace(:stop, env) == :ok
      assert Calls.read_all(ctx.calls) == %{}

      Tracer.trace(:start, env)
      assert Tracer.trace({:local_function, [line: 1], :run, 0}, env) == :ok
      assert Tracer.trace({:alias_reference, [line: 1], Target}, env) == :ok
      assert Tracer.trace(:something_new, env) == :ok
      Tracer.trace(:stop, env)

      assert record!(ctx).calls == []
    end

    test "does nothing for a file it cannot read", ctx do
      env = %{ctx.env | file: Path.join(ctx.project, "lib/missing.ex")}

      Tracer.trace(:start, env)
      Tracer.trace({:remote_function, [line: 1], Target, :fun, 1}, env)
      Tracer.trace(:stop, env)

      assert Calls.read_all(ctx.calls) == %{}
    end
  end
end
