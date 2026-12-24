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
        modules: [A],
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

  # What a record's file has: a tag, the format, the package's version and the outline.
  # The files without a current record, with the reason.
  defp stale(ctx, files), do: ctx.root |> Calls.load(files, ctx.calls) |> elem(1)

  defp put_stored(ctx, rel, outline, format \\ 3, version \\ Calls.version()) do
    File.mkdir_p!(ctx.calls)
    term = {:debt_ceiling_calls, format, version, outline}
    File.write!(Calls.record_path(ctx.calls, rel), :erlang.term_to_binary(term))
  end

  describe "await/2" do
    test "waits for records still being written, and gives up on those that never come", ctx do
      late = record(ctx.root, "lib/a.ex", complete: false)

      # The record is written once the first look has found nothing.
      writer = spawn_link(fn -> receive(do: (:looked -> Calls.write(ctx.calls, late))) end)

      load = fn files ->
        result = Calls.load(ctx.root, files, ctx.calls)
        send(writer, :looked)
        result
      end

      assert Calls.await(["lib/b.ex", "lib/a.ex"], load) ==
               {%{"lib/a.ex" => late}, [{"lib/a.ex", :incomplete}, {"lib/b.ex", :missing}]}

      assert Calls.await([], load) == {%{}, []}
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

    test "the directory is made when it is not there, also when it goes between two records",
         ctx do
      calls = Path.join(ctx.calls, "deeper")
      a = record(ctx.root, "lib/a.ex")

      for _ <- 1..2 do
        assert Calls.write(calls, a) == :ok
        assert Calls.read_all(calls) == %{"lib/a.ex" => a}
        File.rm_rf!(calls)
      end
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

      # The good record's file, changed.
      stored = fn overrides ->
        Calls.record_path(ctx.calls, "lib/a.ex")
        |> File.read!()
        |> :erlang.binary_to_term()
        |> elem(3)
        |> Map.merge(Map.new([file: "lib/b.ex"] ++ overrides))
      end

      put_stored(ctx, "lib/b.ex", stored.([]))
      assert %{"lib/b.ex" => _} = Calls.read_all(ctx.calls)

      malformed = [
        %{file: "lib/b.ex"},
        # With its calls as they are, not packed.
        record(ctx.root, "lib/b.ex"),
        stored.(calls: "not a term"),
        stored.(calls: :erlang.term_to_binary([%{caller: :x}])),
        stored.(callees: :none),
        stored.(callees: [:not_a_callee]),
        stored.(errors: [:not_a_string]),
        stored.(errors: ["an improper" | "list"]),
        stored.(sha256: nil),
        stored.(compiled_at: nil),
        stored.(extra: 1),
        {:not, :a, :map}
      ]

      # Each where a good record of its file is read.
      for term <- malformed do
        put_stored(ctx, "lib/b.ex", term)
        assert Calls.read_all(ctx.calls) == good

        assert Calls.load(ctx.root, ["lib/b.ex"], ctx.calls) |> elem(1) == [
                 {"lib/b.ex", :missing}
               ]
      end

      # A well-formed record under another file's name.
      File.cp!(Calls.record_path(ctx.calls, "lib/a.ex"), Calls.record_path(ctx.calls, "lib/b.ex"))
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

  describe "outlines/3" do
    test "gives what load/3 gives, with the callees for the calls until expand/1", ctx do
      [call] = record(ctx.root, "lib/a.ex").calls
      calls = [call, %{call | line: 3}, %{call | callee: {B, :struct}, line: 4}]
      a = record(ctx.root, "lib/a.ex", calls: calls)
      b = record(ctx.root, "lib/b.ex", complete: false, calls: [])
      :ok = Calls.write(ctx.calls, a)
      :ok = Calls.write(ctx.calls, b)
      files = ["lib/none.ex", "lib/b.ex", "lib/a.ex"]

      assert {outlines, stale} = Calls.outlines(ctx.root, files, ctx.calls)
      assert {records, ^stale} = Calls.load(ctx.root, files, ctx.calls)
      assert Map.keys(outlines) == ["lib/a.ex", "lib/b.ex"]

      for {file, outline} <- outlines do
        assert Calls.expand(outline) == {:ok, records[file]}
        assert Calls.callees(outline) == Calls.callees(records[file])
      end

      assert Calls.callees(outlines["lib/a.ex"]) == [{B, :go, 1}, {B, :struct}]
    end

    test "calls that are not of this version's shape are found by expand/1, and by load/3", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex", calls: [%{callee: {B, :go, 1}}]))

      assert {%{"lib/a.ex" => outline}, []} =
               Calls.outlines(ctx.root, ["lib/a.ex"], ctx.calls)

      assert Calls.expand(outline) == :invalid
      assert Calls.expand(%{outline | calls: "corrupt"}) == :invalid

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) == {%{}, [{"lib/a.ex", :missing}]}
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

  describe "delete_unreadable/1" do
    test "deletes corrupt records and those of another version, and nothing else", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      put_stored(ctx, "lib/b.ex", :anything, 1, "0.0.0-other")
      File.write!(Calls.record_path(ctx.calls, "lib/c.ex"), "corrupt")
      kept = ["notes.txt", "notes.etf", String.duplicate("a", 64) <> ".txt"]
      for name <- kept, do: File.write!(Path.join(ctx.calls, name), "kept")

      assert Calls.delete_unreadable(ctx.calls) == :ok

      assert Enum.sort(File.ls!(ctx.calls)) ==
               Enum.sort([Path.basename(Calls.record_path(ctx.calls, "lib/a.ex")) | kept])

      assert Calls.delete_unreadable(Path.join(ctx.tmp_dir, "none")) == :ok
    end
  end

  test "compiler_module?/1 names the modules whose calls are not recorded" do
    for module <- [Kernel, Kernel.SpecialForms, Module, :elixir_def, :elixir_utils],
        do: assert(Calls.compiler_module?(module))

    for module <- [Enum, Kernel.ParallelCompiler, :elixir, :ets, Module.Types],
        do: refute(Calls.compiler_module?(module))
  end

  describe "the files without a current record" do
    test "lists files with no record, another content hash or another version", ctx do
      File.write!(Path.join(ctx.root, "lib/c.ex"), "defmodule C do\nend\n")
      File.write!(Path.join(ctx.root, "lib/d.ex"), "defmodule D do\nend\n")
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/c.ex", version: "0.0.0-other"))
      File.write!(Path.join(ctx.root, "lib/b.ex"), "defmodule B do\n  # edited\nend\n")

      files = ["lib/d.ex", "lib/c.ex", "lib/b.ex", "lib/a.ex"]

      assert Calls.load(ctx.root, files, ctx.calls) |> elem(1) == [
               {"lib/b.ex", :outdated},
               {"lib/c.ex", :outdated},
               {"lib/d.ex", :missing}
             ]
    end

    test "a record of another version or format is outdated, whatever it holds", ctx do
      for {format, version} <- [
            {3, "0.0.0-other"},
            {1, Calls.version()},
            {2, Calls.version()},
            {4, Calls.version()}
          ],
          outline <- [:anything, record(ctx.root, "lib/a.ex")] do
        put_stored(ctx, "lib/a.ex", outline, format, version)

        assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) == {%{}, [{"lib/a.ex", :outdated}]}
        assert Calls.read_all(ctx.calls) == %{}

        # Whose it is cannot be read, and the next compile of its file writes it anew.
        assert Calls.prune(ctx.root, ctx.calls) == []
        assert File.exists?(Calls.record_path(ctx.calls, "lib/a.ex"))
      end
    end

    test "content decides, not mtimes", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      File.touch!(Path.join(ctx.root, "lib/a.ex"), System.os_time(:second) + 100)

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) |> elem(1) == []
    end

    test "a record whose module has no beam in the ebin is outdated, only when an ebin is given",
         ctx do
      ebin = Path.join(ctx.tmp_dir, "ebin")
      File.mkdir_p!(ebin)
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", modules: []))

      files = ["lib/a.ex", "lib/b.ex"]
      assert Calls.load(ctx.root, files, ctx.calls) |> elem(1) == []
      assert {_, [{"lib/a.ex", :outdated}]} = Calls.load(ctx.root, files, ctx.calls, ebin)
      assert {_, [{"lib/a.ex", :outdated}]} = Calls.outlines(ctx.root, files, ctx.calls, ebin)
      assert {_, [{"lib/a.ex", :outdated}]} = Calls.load(ctx.root, files, ctx.calls, ebin <> "x")

      File.write!(Path.join(ebin, "Elixir.A.beam"), "")
      assert {_, []} = Calls.load(ctx.root, files, ctx.calls, ebin)
    end

    test "a corrupt record and a missing file are stale", ctx do
      File.mkdir_p!(ctx.calls)
      File.write!(Calls.record_path(ctx.calls, "lib/a.ex"), "corrupt")

      assert stale(ctx, ["lib/a.ex", "lib/gone.ex"]) ==
               [{"lib/a.ex", :missing}, {"lib/gone.ex", :missing}]
    end

    test "a record whose source file is gone is outdated", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex"))
      File.rm!(Path.join(ctx.root, "lib/a.ex"))

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) |> elem(1) == [{"lib/a.ex", :outdated}]
    end

    test "an incomplete record is stale, as incomplete only while it matches the file", ctx do
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex", complete: false))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", complete: false))
      File.write!(Path.join(ctx.root, "lib/b.ex"), "defmodule B do\n  # edited\nend\n")

      assert stale(ctx, ["lib/a.ex", "lib/b.ex"]) ==
               [{"lib/a.ex", :incomplete}, {"lib/b.ex", :outdated}]

      assert %{"lib/a.ex" => %{complete: false}} = Calls.read_all(ctx.calls)
    end

    test "a record of a file known to rescue a failure is current, until it is written again",
         ctx do
      rescued = record(ctx.root, "lib/a.ex", complete: :rescued)
      :ok = Calls.write(ctx.calls, rescued)

      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) == {%{"lib/a.ex" => rescued}, []}

      :ok = Calls.write(ctx.calls, %{rescued | sha256: Calls.hash("other")})
      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) |> elem(1) == [{"lib/a.ex", :outdated}]
    end

    test "a record the tracer dropped a call from is stale, whatever compiles again", ctx do
      errors = [":remote_function: ** (RuntimeError) boom"]
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/a.ex", errors: errors))
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", errors: errors, complete: false))

      assert {%{"lib/a.ex" => %{errors: ^errors}}, [{"lib/a.ex", :errors}, {"lib/b.ex", :errors}]} =
               Calls.load(ctx.root, ["lib/a.ex", "lib/b.ex"], ctx.calls)

      File.write!(Path.join(ctx.root, "lib/a.ex"), "defmodule A do\n  # edited\nend\n")
      assert Calls.load(ctx.root, ["lib/a.ex"], ctx.calls) |> elem(1) == [{"lib/a.ex", :outdated}]
    end

    test "a record that does not say whether it is complete is missing", ctx do
      unsaid = Map.delete(record(ctx.root, "lib/a.ex"), :complete)
      :ok = Calls.write(ctx.calls, unsaid)
      :ok = Calls.write(ctx.calls, record(ctx.root, "lib/b.ex", complete: nil))

      assert stale(ctx, ["lib/a.ex", "lib/b.ex"]) ==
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
