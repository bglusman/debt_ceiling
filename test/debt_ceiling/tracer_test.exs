defmodule DebtCeiling.TracerTest do
  # Not async: the tracer is a global compiler option, its directories are application env, and the
  # fixture modules load under fixed names.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias DebtCeiling.Calls

  alias DebtCeiling.Fixtures.Traced.{
    Caller,
    Dynamic,
    Keeper,
    Relocated,
    Second,
    Slow,
    Target,
    Waiting
  }

  alias DebtCeiling.Tracer

  setup {DebtCeiling.Test.TmpDir, :unique}

  @fixture Path.expand("../fixtures/traced_app", __DIR__)

  defmodule Probe do
    @moduledoc false
    # A second tracer that reports each file's `:start`, `:defmodule` and `:stop` (and the process it ran
    # in) to the test, which shows the order the parallel compiler ran the files in and when all are done.
    def trace(event, env) when event in [:start, :defmodule, :stop] do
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

  # The files without a current record, with the reason.
  defp stale(ctx, files), do: ctx.project |> Calls.load(files, ctx.calls) |> elem(1)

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

  # Compiles the fixture files (relative to the copied project) with the tracer; the modules are
  # unloaded and `out` leaves the code path when the test exits.
  defp compile!(ctx, files) do
    {:ok, modules, _diagnostics} = compile(ctx, files)
    modules
  end

  defp compile(ctx, files) do
    out = Path.join(ctx.tmp_dir, "ebin")
    File.mkdir_p!(out)
    previous = Code.get_compiler_option(:tracers)
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:tracers, [Tracer, Probe])
    # Mix compiles with debug info; a bare compiler does not.
    Code.put_compiler_option(:debug_info, true)
    :persistent_term.put({Probe, :test}, self())

    try do
      result =
        files
        |> Enum.map(&Path.join(ctx.project, &1))
        |> Kernel.ParallelCompiler.compile_to_path(out, return_diagnostics: true)

      Process.put(:events, await_stops([]))

      # compile_to_path/3 may leave `out` on the code path, where the next compile would find the
      # modules again and warn that it redefines them.
      on_exit(fn ->
        with {:ok, modules, _diagnostics} <- result, do: Enum.each(modules, &unload/1)
        Code.delete_path(out)
      end)

      result
    after
      Code.put_compiler_option(:tracers, previous)
      Code.put_compiler_option(:debug_info, debug_info)
      :persistent_term.erase({Probe, :test})
    end
  end

  # The files' events, in order, once every started file has stopped: the parallel compiler can
  # return before the last `:stop`, which writes the record. Every `:start` was sent before that.
  defp await_stops(events) do
    waiting =
      Enum.count(events, &(elem(&1, 0) == :start)) > Enum.count(events, &(elem(&1, 0) == :stop))

    receive do
      {:probe, event, file, pid} -> await_stops(events ++ [{event, file, pid}])
    after
      if(waiting, do: 5_000, else: 0) ->
        refute waiting, "a file started but did not stop: #{inspect(events)}"
        events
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
        call({Caller, :body}, {Target, :import}, line.("import DebtCeiling"), :import),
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

    test "counts apply/3 and Function.capture/3 whose module, function and arguments are literal",
         ctx do
      compile!(ctx, ["lib/target.ex", "lib/dynamic.ex"])
      %{"lib/dynamic.ex" => record} = Calls.read_all(ctx.calls)
      line = &line_of(ctx, "lib/dynamic.ex", &1)
      fun = {Target, :fun, 1}
      defaults = {Target, :defaults, 2}
      caller = fn name, arity -> {Dynamic, name, arity} end

      expected = [
        call(caller.(:plain, 0), fun, line.("def plain"), :apply),
        call(caller.(:kernel, 0), fun, line.("def kernel"), :apply),
        call(caller.(:erlang, 0), fun, line.("def erlang"), :apply),
        call(caller.(:piped, 0), fun, line.("def piped"), :apply),
        call(caller.(:full_name, 0), defaults, line.("def full_name"), :apply),
        call(caller.(:two_on_a_line, 0), fun, line.("def two_on_a_line"), :apply),
        call(
          caller.(:two_on_a_line, 0),
          {Target, :defaults, 1},
          line.("def two_on_a_line"),
          :apply
        ),
        call(caller.(:empty_list, 0), {Target, :fun, 0}, line.("def empty_list"), :apply),
        call(caller.(:with_tail, 0), fun, line.("def with_tail"), :apply),
        call(caller.(:self, 0), {Dynamic, :plain, 0}, line.("def self"), :apply),
        call(caller.(:capture, 0), fun, line.("def capture"), :capture),
        call(caller.(:lambda, 0), fun, line.("def lambda"), :apply)
      ]

      dynamic = Enum.filter(record.calls, &(&1.kind in [:apply, :capture]))
      macros = [line.("def macro"), line.("def generated")]
      {written, by_macro} = Enum.split_with(dynamic, &(&1.line not in macros))

      assert Enum.sort(written) == Enum.sort(expected)

      # Elixir 1.18 tells the tracer nothing of an apply/3 that a macro writes, and so does not count it
      # in a module whose own calls are the macro's; here the file's other calls make it read.
      assert [
               %{callee: ^fun, caller: {Dynamic, :macro, 0}, via_macro: false},
               %{callee: ^fun, caller: {Dynamic, :generated, 0}, via_macro: true}
             ] = Enum.sort_by(by_macro, & &1.line)

      assert record.errors == []
    end

    test "leaves out dynamic calls whose module, function or arguments are only known at runtime",
         ctx do
      compile!(ctx, ["lib/target.ex", "lib/dynamic.ex"])
      %{"lib/dynamic.ex" => record} = Calls.read_all(ctx.calls)

      runtime =
        for text <- ~w(runtime_module runtime_function runtime_args runtime_tail runtime_arity),
            do: line_of(ctx, "lib/dynamic.ex", "def #{text}")

      refute Enum.any?(record.calls, &(&1.kind in [:apply, :capture] and &1.line in runtime))
      # Module-body code has no definition to read.
      refute Enum.any?(record.calls, &(&1.caller == {Dynamic, :body} and &1.kind == :apply))
      # `&Target.fun/1` is an ordinary call, counted once as such.
      ordinary = line_of(ctx, "lib/dynamic.ex", "def ordinary_capture")
      assert [%{kind: :remote_function}] = Enum.filter(record.calls, &(&1.line == ordinary))
    end

    test "reads the calls of nested modules, each in its own module", ctx do
      File.write!(Path.join(ctx.project, "lib/nested_dynamic.ex"), """
      defmodule DebtCeiling.Fixtures.Traced.Outer do
        def a, do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [1])

        defmodule Inner do
          def b, do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [2])
        end

        def c, do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [3])
      end
      """)

      compile!(ctx, ["lib/target.ex", "lib/nested_dynamic.ex"])
      %{"lib/nested_dynamic.ex" => record} = Calls.read_all(ctx.calls)
      outer = DebtCeiling.Fixtures.Traced.Outer
      inner = DebtCeiling.Fixtures.Traced.Outer.Inner

      assert Enum.map(calls_into(record, [Target]), &{&1.caller, &1.line}) ==
               [{{outer, :a, 0}, 2}, {{inner, :b, 0}, 5}, {{outer, :c, 0}, 8}]
    end

    test "counts an apply/3 a macro writes, except on Elixir 1.18.0 to 1.18.3, which tell the tracer nothing of it",
         ctx do
      File.write!(Path.join(ctx.project, "lib/macro_only.ex"), """
      defmodule DebtCeiling.Fixtures.Traced.MacroOnly do
        require DebtCeiling.Fixtures.Traced.Target
        def a, do: DebtCeiling.Fixtures.Traced.Target.dynamic(1)
      end
      """)

      compile!(ctx, ["lib/target.ex", "lib/macro_only.ex"])
      %{"lib/macro_only.ex" => record} = Calls.read_all(ctx.calls)
      applies = Enum.filter(record.calls, &(&1.kind == :apply))

      # Found by running this on each release: 1.18.0, 1.18.2 and 1.18.3 report none, 1.18.4 to 1.18.6 do.
      if Version.match?(System.version(), ">= 1.18.0 and < 1.18.4"),
        do: assert(applies == []),
        else: assert([%{callee: {Target, :fun, 1}}] = applies)
    end

    test "says so when a module that uses apply/3 has no debug info to read", ctx do
      File.write!(Path.join(ctx.project, "lib/no_debug.ex"), """
      defmodule DebtCeiling.Fixtures.Traced.NoDebug do
        @compile {:debug_info, false}
        def a, do: apply(DebtCeiling.Fixtures.Traced.Target, :fun, [1])
      end

      defmodule DebtCeiling.Fixtures.Traced.NoDebugNoApply do
        @compile {:debug_info, false}
        def a, do: DebtCeiling.Fixtures.Traced.Target.fun(1)
      end
      """)

      compile!(ctx, ["lib/target.ex", "lib/no_debug.ex"])
      %{"lib/no_debug.ex" => record} = Calls.read_all(ctx.calls)

      assert [error] = record.errors
      assert error =~ "NoDebug uses apply/3"
      assert error =~ "debug_info: false"
      assert stale(ctx, ["lib/no_debug.ex"]) == [{"lib/no_debug.ex", :errors}]
    end

    test "records the modules the file defined, nested ones included", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])
      %{"lib/caller.ex" => record} = Calls.read_all(ctx.calls)

      assert Caller in record.modules and Second.Nested in record.modules
      assert record.modules == Enum.sort(Enum.uniq(record.modules))
      assert Enum.all?(record.modules, &File.regular?(Path.join(ctx.tmp_dir, "ebin/#{&1}.beam")))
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

      assert stale(ctx, ["lib/caller.ex", "lib/target.ex"]) == []
    end

    test "a file suspended by the parallel compiler keeps the calls from before the wait", ctx do
      compile!(ctx, ["suspend/waiting.ex", "suspend/slow.ex"])

      events = Process.get(:events)

      # waiting.ex ran in one process and was suspended: the module of slow.ex, which it needs, was not
      # begun when it started, and it could not stop before that module was there. (Which file starts
      # first is up to the scheduler, as is which stops first.)
      assert [waiting_pid] = for({:start, "waiting.ex", pid} <- events, do: pid)
      started = Enum.find_index(events, &(&1 == {:start, "waiting.ex", waiting_pid}))
      stopped = Enum.find_index(events, &(&1 == {:stop, "waiting.ex", waiting_pid}))
      slow_defined = Enum.find_index(events, &match?({:defmodule, "slow.ex", _}, &1))
      assert started < slow_defined
      assert slow_defined < stopped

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

    test "calls located in another file belong to the file being compiled", ctx do
      compile!(ctx, ["lib/target.ex", "lib/located.ex", "lib/relocated.ex"])
      records = Calls.read_all(ctx.calls)
      record = records["lib/relocated.ex"]
      line = &line_of(ctx, "lib/relocated.ex", &1)
      kept_line = line_of(ctx, "lib/located.ex", "def kept_def")
      fun = {Target, :fun, 1}

      # `@file` is resolved against the directory the compiler runs in, here outside the root.
      template = Path.expand("templates/page.eex")

      assert Enum.sort(calls_into(record, [Target, Keeper])) ==
               Enum.sort([
                 call(
                   {Relocated, :body},
                   {Keeper, :__using__, 1},
                   line.("use Debt"),
                   :remote_macro
                 ),
                 call({Relocated, :before, 0}, fun, line.("def before"), :remote_function),
                 {Relocated, :kept_def, 0}
                 |> call(fun, kept_line, :remote_function)
                 |> Map.put(:at, {"lib/located.ex", kept_line}),
                 {Relocated, :template, 0}
                 |> call(fun, line.("def template"), :remote_function)
                 |> Map.put(:at, {template, line.("def template")})
               ])

      assert calls_into(records["lib/located.ex"], [Target]) == []
    end

    test "leaves out the compiler's own calls", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])

      callees =
        for {_file, record} <- Calls.read_all(ctx.calls), call <- record.calls do
          elem(call.callee, 0)
        end

      refute Enum.any?(callees, &(&1 in [Kernel, Kernel.SpecialForms, Module]))
      refute Enum.any?(callees, &String.starts_with?(Atom.to_string(&1), "elixir_"))
    end

    test "a file that fails to compile has an incomplete record until it compiles again", ctx do
      file = Path.join(ctx.project, "lib/failing.ex")

      source = fn rest ->
        """
        defmodule DebtCeiling.Fixtures.Traced.Failing do
          def a, do: String.upcase("a")
          #{rest}
        end
        """
      end

      for rest <- [
            ~s(raise "boom"),
            "def b, do: undefined_variable",
            "defmodule In, do: raise(1)"
          ] do
        File.write!(file, source.("def b, do: :ok"))
        capture_io(:stderr, fn -> compile!(ctx, ["lib/failing.ex"]) end)
        assert %{"lib/failing.ex" => %{complete: true}} = Calls.read_all(ctx.calls)
        assert stale(ctx, ["lib/failing.ex"]) == []

        File.write!(file, source.(rest))

        capture_io(:stderr, fn ->
          assert {:error, _errors, _warnings} = compile(ctx, ["lib/failing.ex"])
        end)

        assert stale(ctx, ["lib/failing.ex"]) ==
                 [{"lib/failing.ex", :incomplete}],
               rest
      end
    end

    test "a file that rescues a failing module compiles, with an incomplete record", ctx do
      File.write!(Path.join(ctx.project, "lib/rescued.ex"), """
      try do
        defmodule DebtCeiling.Fixtures.Traced.Unfinished do
          raise "boom"
        end
      rescue
        RuntimeError -> :ok
      end

      defmodule DebtCeiling.Fixtures.Traced.Rescued do
        def a, do: String.upcase("a")
      end
      """)

      compile!(ctx, ["lib/rescued.ex"])

      assert stale(ctx, ["lib/rescued.ex"]) ==
               [{"lib/rescued.ex", :incomplete}]

      assert [%{callee: {String, :upcase, 1}}] =
               calls_into(Calls.read_all(ctx.calls)["lib/rescued.ex"], [String])
    end

    for name <- ["__CALLER__.file", "Path.relative_to_cwd(__CALLER__.file)"] do
      test "code a macro compiles as #{name} belongs to the caller's file", ctx do
        file = Path.join(ctx.project, "lib/nesting.ex")

        source = fn rest ->
          """
          defmodule DebtCeiling.Fixtures.Traced.Nester do
            defmacro nest do
              Code.compile_string(
                ~s|defmodule DebtCeiling.Fixtures.Traced.Nested do
                  def a, do: String.upcase("a")
                end|,
                #{unquote(name)}
              )

              :ok
            end
          end

          defmodule DebtCeiling.Fixtures.Traced.Nesting do
            require DebtCeiling.Fixtures.Traced.Nester
            def b, do: String.downcase("B")
            DebtCeiling.Fixtures.Traced.Nester.nest()
            #{rest}
          end
          """
        end

        on_exit(fn -> unload(DebtCeiling.Fixtures.Traced.Nested) end)

        # The nested compile ends well, but the module around it fails.
        File.write!(file, source.(~s(raise "boom")))

        capture_io(:stderr, fn ->
          assert {:error, [%{message: message}], _warnings} = compile(ctx, ["lib/nesting.ex"])
          assert message =~ "boom"
        end)

        assert stale(ctx, ["lib/nesting.ex"]) ==
                 [{"lib/nesting.ex", :incomplete}]

        # A good compile replaces the incomplete record, with the calls of both.
        File.write!(file, source.(""))
        capture_io(:stderr, fn -> compile!(ctx, ["lib/nesting.ex"]) end)
        assert stale(ctx, ["lib/nesting.ex"]) == []

        callees =
          for call <- calls_into(Calls.read_all(ctx.calls)["lib/nesting.ex"], [String]) do
            call.callee
          end

        assert Enum.sort(callees) == [{String, :downcase, 1}, {String, :upcase, 1}]
      end
    end

    test "compiling some files again leaves the other files' records alone", ctx do
      compile!(ctx, ["lib/target.ex", "lib/caller.ex"])
      before = Calls.read_all(ctx.calls)
      caller = Path.join(ctx.project, "lib/caller.ex")
      File.write!(caller, String.replace(File.read!(caller), "Target.fun(1)", "Target.mac(1)"))

      capture_io(:stderr, fn -> compile!(ctx, ["lib/caller.ex"]) end)
      again = Calls.read_all(ctx.calls)

      assert again["lib/target.ex"] == before["lib/target.ex"]
      assert again["lib/caller.ex"].sha256 == sha256(caller)
      assert again["lib/caller.ex"].calls != before["lib/caller.ex"].calls
      assert stale(ctx, ["lib/caller.ex", "lib/target.ex"]) == []
    end

    test "skips files outside the root", ctx do
      put_env(:root, Path.join(ctx.project, "suspend"))
      compile!(ctx, ["lib/target.ex"])

      assert Calls.read_all(ctx.calls) == %{}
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

    test "attributes events to the innermost file being compiled", ctx do
      env = ctx.env
      inner = %{env | file: "nofile"}
      event = &{:remote_function, [line: &1], Target, :fun, 1}

      Tracer.trace(:start, env)
      Tracer.trace(:start, inner)
      Tracer.trace(event.(1), inner)
      Tracer.trace(:stop, inner)
      Tracer.trace(event.(2), env)
      Tracer.trace(:stop, env)

      assert [%{line: 2} = call] = record!(ctx).calls
      refute Map.has_key?(call, :at)
    end

    test "a nested compile of the same file writes nothing until the outer one stops", ctx do
      env = ctx.env
      event = &{:remote_function, [line: &1], Target, :fun, 1}

      Tracer.trace(:start, env)
      Tracer.trace(event.(3), env)
      Tracer.trace(:start, env)
      Tracer.trace(event.(3), env)
      Tracer.trace({:remote_function, :malformed, Target, :fun, 1}, env)
      Tracer.trace(:stop, env)
      assert Calls.read_all(ctx.calls) == %{}

      Tracer.trace(event.(1), env)
      Tracer.trace(:stop, env)
      record = record!(ctx)
      assert Enum.map(record.calls, & &1.line) == [1, 3, 3]
      assert [_] = record.errors
      assert record.complete
    end

    test "removes the file's record as soon as it starts compiling", ctx do
      Tracer.trace(:start, ctx.env)
      Tracer.trace(:stop, ctx.env)
      assert record!(ctx)

      Tracer.trace(:start, ctx.env)
      assert Calls.read_all(ctx.calls) == %{}
      Tracer.trace(:stop, ctx.env)
      assert record!(ctx)
    end

    test "does nothing for a file it cannot read", ctx do
      env = %{ctx.env | file: Path.join(ctx.project, "lib/missing.ex")}

      Tracer.trace(:start, env)
      Tracer.trace({:remote_function, [line: 1], Target, :fun, 1}, env)
      Tracer.trace(:stop, env)

      assert Calls.read_all(ctx.calls) == %{}
    end
  end

  describe "compile_kind/2, which tells a whole compile from a direct one" do
    setup do
      %{run: self(), starter: spawn(fn -> :ok end)}
    end

    # `Process.info/2` for the two processes, with the stacks given (a missing one cannot be read).
    defp info(%{run: run, starter: starter}, stacks) do
      fn
        ^run, :parent -> {:parent, starter}
        pid, :backtrace -> if stack = stacks[pid], do: {:backtrace, stack}
        _pid, _key -> nil
      end
    end

    test "the starter's stack names the task of a whole compile", ctx do
      stacks = %{
        ctx.run => "Mix.Compilers.Elixir.compile",
        ctx.starter => "Mix.Tasks.Compile.All.run"
      }

      assert Tracer.compile_kind(ctx.run, info(ctx, stacks)) == :whole
    end

    test "two stacks read that do not name it are a direct run", ctx do
      stacks = %{
        ctx.run => "Kernel.ParallelCompiler",
        ctx.starter => "Mix.Tasks.Compile.Elixir.run"
      }

      assert Tracer.compile_kind(ctx.run, info(ctx, stacks)) == :direct
    end

    # What cannot be seen is not a direct run: it is enrolled, which costs a recompile at worst,
    # while a whole compile left out would keep the records of a compile that failed.
    test "a stack that cannot be read is unknown, never direct", ctx do
      assert Tracer.compile_kind(ctx.run, info(ctx, %{ctx.run => "x"})) == :unknown
      assert Tracer.compile_kind(ctx.run, info(ctx, %{ctx.starter => "x"})) == :unknown
      assert Tracer.compile_kind(ctx.run, info(ctx, %{})) == :unknown
      assert Tracer.compile_kind(ctx.run, fn _pid, _key -> raise ArgumentError end) == :unknown
      assert Tracer.compile_kind(ctx.run, fn _pid, _key -> :undefined end) == :unknown
    end

    test "a starter that cannot be named (before OTP 25) is unknown", ctx do
      no_parent = fn
        _pid, :parent -> raise ArgumentError
        _pid, :backtrace -> {:backtrace, "Kernel.ParallelCompiler"}
      end

      assert Tracer.compile_kind(ctx.run, no_parent) == :unknown
    end
  end

  describe "forget_dead/2, the rows of runs that are over" do
    setup do
      table = :ets.new(:rows, [:public, :set])
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, _, _, _}
      %{table: table, dead: dead}
    end

    defp rows(table, run), do: :ets.match_object(table, {{:file, run, :_}, :_, :_, :_, :_})

    test "a direct run's rows go at once", %{table: table, dead: dead} do
      :ets.insert(table, [{{:run, dead}, false, 0}, {{:file, dead, "lib/a.ex"}, self(), 1, 2, 3}])
      Tracer.forget_dead(table, 1)
      assert rows(table, dead) == []
      assert :ets.lookup(table, {:run, dead}) == []
    end

    # The callback runs after the compile's process has ended, however long the compile took, so a
    # compile that started a minute ago keeps its rows for the callback.
    test "a whole run that is over keeps its rows for a minute, whatever its age", ctx do
      %{table: table, dead: dead} = ctx
      :ets.insert(table, [{{:run, dead}, true, 0}, {{:file, dead, "lib/a.ex"}, self(), 1, 2, 3}])

      Tracer.forget_dead(table, 500)
      assert [_] = rows(table, dead)

      Tracer.forget_dead(table, 560)
      assert [_] = rows(table, dead)

      Tracer.forget_dead(table, 561)
      assert rows(table, dead) == []
      assert :ets.lookup(table, {:run, dead}) == []
      assert :ets.lookup(table, {:ended, dead}) == []
    end

    test "a run that is alive keeps its rows", %{table: table} do
      :ets.insert(table, [
        {{:run, self()}, true, 0},
        {{:file, self(), "lib/a.ex"}, self(), 1, 2, 3}
      ])

      Tracer.forget_dead(table, 10_000)
      assert [_] = rows(table, self())
    end
  end
end
