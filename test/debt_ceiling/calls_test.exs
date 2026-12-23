defmodule DebtCeiling.CallsTest do
  # Not async: `root/0` and `calls_dir/0` read application env, and one test enters a Mix project.
  use ExUnit.Case, async: false

  alias DebtCeiling.AtomicFile
  alias DebtCeiling.Calls
  alias DebtCeiling.Calls.Paths

  setup {DebtCeiling.Test.TmpDir, :unique}

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "defmodule A do\nend\n")
    File.write!(Path.join(root, "lib/b.ex"), "defmodule B do\nend\n")
    %{root: root, calls: Path.join(dir, "calls")}
  end

  defp record(root, rel, overrides \\ []) do
    content = File.read!(Path.join(root, rel))

    Map.merge(
      %{
        file: rel,
        sha256: Calls.hash(content),
        version: Calls.version(),
        compiled_at: System.os_time(),
        complete: true,
        calls: [
          %{
            caller: {A, :run, 0},
            callee: {B, :go, 1},
            line: 2,
            kind: :remote_function,
            via_macro: false
          }
        ],
        errors: []
      },
      Map.new(overrides)
    )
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

  describe "await/3" do
    test "waits for records still being written, and gives up on those that never come", ctx do
      late = record(ctx.root, "lib/a.ex", complete: false)

      task =
        Task.async(fn ->
          Process.sleep(60)
          Calls.write(ctx.calls, late)
        end)

      assert Calls.await(ctx.root, ["lib/b.ex", "lib/a.ex"], ctx.calls) ==
               {%{"lib/a.ex" => late}, [{"lib/a.ex", :incomplete}, {"lib/b.ex", :missing}]}

      assert Task.await(task) == :ok
      assert Calls.await(ctx.root, [], ctx.calls) == {%{}, []}
    end
  end

  describe "write/2 and read_all/1" do
    test "a record round-trips, named by the SHA-256 of its path", ctx do
      record = record(ctx.root, "lib/a.ex")

      assert Calls.write(ctx.calls, record) == :ok

      digest = Base.encode16(:crypto.hash(:sha256, "lib/a.ex"), case: :lower)
      assert Calls.record_path(ctx.calls, "lib/a.ex") == Path.join(ctx.calls, digest <> ".etf")
      assert File.exists?(Calls.record_path(ctx.calls, "lib/a.ex"))
      assert Calls.read_all(ctx.calls) == %{"lib/a.ex" => record}
    end

    test "a call may carry the place it is located at, and may be an import", ctx do
      [call] = record(ctx.root, "lib/a.ex").calls
      located = Map.put(call, :at, {"lib/page.eex", 3})
      import = %{call | callee: {B, :import}, kind: :import}
      record = record(ctx.root, "lib/a.ex", calls: [located, import])

      assert Calls.write(ctx.calls, record) == :ok
      assert Calls.read_all(ctx.calls) == %{"lib/a.ex" => record}

      malformed = record(ctx.root, "lib/a.ex", calls: [Map.put(call, :at, "lib/page.eex:3")])
      assert Calls.write(ctx.calls, malformed) == :ok
      assert Calls.read_all(ctx.calls) == %{}
    end

    test "a record that cannot be written is an error naming it", ctx do
      File.write!(ctx.calls, "a file where the directory should be")

      assert {:error, message} = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      assert message =~ ctx.calls
    end

    test "a missing directory reads as no records", ctx do
      assert Calls.read_all(ctx.calls) == %{}
    end

    test "leaves out unreadable, malformed and misplaced records", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      good = Calls.read_all(ctx.calls)

      File.write!(Path.join(ctx.calls, "garbage.etf"), "not a term")
      File.write!(Path.join(ctx.calls, "other.txt"), "ignored")

      malformed = [
        %{file: "lib/a.ex"},
        record(ctx.root, "lib/b.ex", calls: [%{caller: :x}]),
        record(ctx.root, "lib/b.ex", errors: [:not_a_string]),
        record(ctx.root, "lib/b.ex", errors: ["an improper" | "list"]),
        record(ctx.root, "lib/b.ex", sha256: nil),
        record(ctx.root, "lib/b.ex", compiled_at: nil),
        record(ctx.root, "lib/b.ex", extra: 1),
        {:not, :a, :map}
      ]

      for {term, index} <- Enum.with_index(malformed) do
        File.write!(Path.join(ctx.calls, "#{index}.etf"), :erlang.term_to_binary(term))
      end

      # A well-formed record under another file's name.
      File.write!(
        Calls.record_path(ctx.calls, "lib/b.ex"),
        :erlang.term_to_binary(record(ctx.root, "lib/a.ex"))
      )

      assert Calls.read_all(ctx.calls) == good
    end
  end

  describe "load/3" do
    test "gives the records of the given files, stale ones too, and why each is stale", ctx do
      a = record(ctx.root, "lib/a.ex")
      b = record(ctx.root, "lib/b.ex", complete: false)
      :ok = Calls.write(ctx.calls, a)
      :ok = Calls.write(ctx.calls, b)

      assert Calls.load(ctx.root, ["lib/none.ex", "lib/b.ex", "lib/a.ex"], ctx.calls) ==
               {%{"lib/a.ex" => a, "lib/b.ex" => b},
                [{"lib/b.ex", :incomplete}, {"lib/none.ex", :missing}]}

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) == {%{"lib/a.ex" => a}, []}

      assert Calls.load(ctx.root, ["lib/a.ex"], Path.join(ctx.tmp_dir, "none")) ==
               {%{}, [{"lib/a.ex", :missing}]}
    end
  end

  describe "delete/2" do
    test "deletes the records of the given files; one that has none is fine", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex"))

      assert Calls.delete(ctx.calls, ["lib/a.ex", "lib/none.ex"]) == :ok
      assert Map.keys(Calls.read_all(ctx.calls)) == ["lib/b.ex"]
    end
  end

  test "compiler_module?/1 names the modules whose calls are not recorded" do
    for module <- [Kernel, Kernel.SpecialForms, Module, :elixir_def, :elixir_utils],
        do: assert(Calls.compiler_module?(module))

    for module <- [Enum, Kernel.ParallelCompiler, :elixir, :ets, Module.Types],
        do: refute(Calls.compiler_module?(module))
  end

  describe "stale/3" do
    test "lists files with no record, another content hash or another version", ctx do
      File.write!(Path.join(ctx.root, "lib/c.ex"), "defmodule C do\nend\n")
      File.write!(Path.join(ctx.root, "lib/d.ex"), "defmodule D do\nend\n")
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/c.ex", version: "0.0.0-other"))
      File.write!(Path.join(ctx.root, "lib/b.ex"), "defmodule B do\n  # edited\nend\n")

      files = ["lib/d.ex", "lib/c.ex", "lib/b.ex", "lib/a.ex"]

      assert Calls.stale(ctx.root, files, ctx.calls) == [
               {"lib/b.ex", :outdated},
               {"lib/c.ex", :outdated},
               {"lib/d.ex", :missing}
             ]
    end

    test "content decides, not mtimes", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      File.touch!(Path.join(ctx.root, "lib/a.ex"), System.os_time(:second) + 100)

      assert Calls.stale(ctx.root, ["lib/a.ex"], ctx.calls) == []
    end

    test "a corrupt record and a missing file are stale", ctx do
      File.mkdir_p!(ctx.calls)
      File.write!(Calls.record_path(ctx.calls, "lib/a.ex"), "corrupt")

      assert Calls.stale(ctx.root, ["lib/a.ex", "lib/gone.ex"], ctx.calls) ==
               [{"lib/a.ex", :missing}, {"lib/gone.ex", :missing}]
    end

    test "a record whose source file is gone is outdated", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      File.rm!(Path.join(ctx.root, "lib/a.ex"))

      assert Calls.stale(ctx.root, ["lib/a.ex"], ctx.calls) == [{"lib/a.ex", :outdated}]
    end

    test "an incomplete record is stale, as incomplete only while it matches the file", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex", complete: false))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", complete: false))
      File.write!(Path.join(ctx.root, "lib/b.ex"), "defmodule B do\n  # edited\nend\n")

      assert Calls.stale(ctx.root, ["lib/a.ex", "lib/b.ex"], ctx.calls) ==
               [{"lib/a.ex", :incomplete}, {"lib/b.ex", :outdated}]

      assert %{"lib/a.ex" => %{complete: false}} = Calls.read_all(ctx.calls)
    end

    test "a record of a file known to rescue a failure is current, until it is written again",
         ctx do
      rescued = record(ctx.root, "lib/a.ex", complete: :rescued)
      :ok = Calls.write(ctx.calls, rescued)

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) == {%{"lib/a.ex" => rescued}, []}

      :ok = Calls.write(ctx.calls, %{rescued | sha256: Calls.hash("other")})
      assert Calls.stale(ctx.root, ["lib/a.ex"], ctx.calls) == [{"lib/a.ex", :outdated}]
    end

    test "a record the tracer dropped a call from is stale, whatever compiles again", ctx do
      errors = [":remote_function: ** (RuntimeError) boom"]
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex", errors: errors))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", errors: errors, complete: false))

      assert {%{"lib/a.ex" => %{errors: ^errors}}, [{"lib/a.ex", :errors}, {"lib/b.ex", :errors}]} =
               Calls.load(ctx.root, ["lib/a.ex", "lib/b.ex"], ctx.calls)

      File.write!(Path.join(ctx.root, "lib/a.ex"), "defmodule A do\n  # edited\nend\n")
      assert Calls.stale(ctx.root, ["lib/a.ex"], ctx.calls) == [{"lib/a.ex", :outdated}]
    end

    test "a record that does not say whether it is complete is missing", ctx do
      unsaid = Map.delete(record(ctx.root, "lib/a.ex"), :complete)
      :ok = Calls.write(ctx.calls, unsaid)
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", complete: nil))

      assert Calls.stale(ctx.root, ["lib/a.ex", "lib/b.ex"], ctx.calls) ==
               [{"lib/a.ex", :missing}, {"lib/b.ex", :missing}]
    end
  end

  describe "prune/2" do
    test "removes the records of deleted files, corrupt records and leftover temporary files",
         ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex"))
      File.rm!(Path.join(ctx.root, "lib/b.ex"))
      corrupt = Path.join(ctx.calls, "corrupt.etf")
      File.write!(corrupt, "corrupt")
      temp = AtomicFile.temp_path(Calls.record_path(ctx.calls, "lib/a.ex"))
      File.write!(temp, "half")
      File.touch!(temp, System.os_time(:second) - 120)
      # Another compile may be writing this one right now.
      fresh = AtomicFile.temp_path(Calls.record_path(ctx.calls, "lib/a.ex"))
      File.write!(fresh, "half")
      unrelated = Path.join(ctx.calls, "notes.txt")
      File.write!(unrelated, "kept")

      assert Calls.prune(ctx.root, ctx.calls) == ["lib/b.ex"]

      assert Map.keys(Calls.read_all(ctx.calls)) == ["lib/a.ex"]
      refute File.exists?(Calls.record_path(ctx.calls, "lib/b.ex"))
      refute File.exists?(corrupt)
      refute File.exists?(temp)
      assert File.exists?(fresh)
      assert File.exists?(unrelated)
    end

    test "a missing directory prunes nothing", ctx do
      assert Calls.prune(ctx.root, ctx.calls) == []
    end
  end

  describe "relative/2" do
    test "a file inside the root is relative to it, with /", ctx do
      assert Paths.relative(Path.join(ctx.root, "lib/a.ex"), ctx.root) == {:ok, "lib/a.ex"}
      assert Paths.relative(Path.join(ctx.root, "lib/../lib/a.ex"), ctx.root) == {:ok, "lib/a.ex"}
    end

    test "a file outside the root, or the root itself, is not", ctx do
      assert Paths.relative(Path.join(ctx.tmp_dir, "elsewhere.ex"), ctx.root) == :error
      assert Paths.relative(ctx.root <> "-sibling/a.ex", ctx.root) == :error
      assert Paths.relative(ctx.root, ctx.root) == :error
      assert Paths.relative("nofile", ctx.root) == :error
    end
  end

  describe "root/0 and calls_dir/0" do
    test "default to the project's directory and build path" do
      assert Paths.root() == File.cwd!()

      assert Paths.calls_dir() ==
               Path.expand(Path.join(Mix.Project.build_path(), "debt_ceiling/calls"))
    end

    test "application env overrides both (for tests)", ctx do
      put_env(:root, ctx.root)
      put_env(:calls_dir, ctx.calls)

      assert Paths.root() == ctx.root
      assert Paths.calls_dir() == ctx.calls
    end

    test "an umbrella child's root is the umbrella's", ctx do
      umbrella = Path.join(ctx.tmp_dir, "umbrella")
      child = Path.join(umbrella, "apps/child")
      File.mkdir_p!(child)

      File.write!(Path.join(child, "mix.exs"), """
      defmodule DebtCeiling.CallsTest.ChildProject do
        use Mix.Project

        def project do
          [
            app: :calls_test_child,
            version: "0.1.0",
            build_path: "../../_build",
            config_path: "../../config/config.exs",
            deps_path: "../../deps",
            lockfile: "../../mix.lock"
          ]
        end
      end
      """)

      on_exit(fn ->
        :code.purge(DebtCeiling.CallsTest.ChildProject)
        :code.delete(DebtCeiling.CallsTest.ChildProject)
      end)

      in_child = fn ->
        Mix.Project.in_project(:calls_test_child, child, fn _module ->
          {Paths.root(), Paths.calls_dir()}
        end)
      end

      # A lockfile kept in a directory that is no project does not make that directory the root.
      assert {^child, _} = in_child.()

      File.write!(Path.join(umbrella, "mix.exs"), "")
      {root, calls_dir} = in_child.()
      assert root == umbrella

      # MIX_BUILD_PATH (one build per Elixir version) overrides every project's build path, relative
      # to the project's directory.
      build = Path.expand(System.get_env("MIX_BUILD_PATH") || "../../_build/test", child)
      assert calls_dir == Path.join(build, "debt_ceiling/calls")
    end
  end
end
