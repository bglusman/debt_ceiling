defmodule DebtCeiling.Compiler.CheckTest do
  # Runs the check on records written by hand. The compiled modules are this package's own, which have no
  # tags; the tags come from the config.
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Calls, Config, Rule}
  alias DebtCeiling.Compiler.{App, Check, Manifest}
  alias DebtCeiling.Test.ReadTrace

  setup {DebtCeiling.Test.TmpDir, :unique}

  setup %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "defmodule A do\nend\n")

    app = %App{
      name: :my_app,
      root: root,
      dir: root,
      source_paths: ["lib"],
      calls_dir: Path.join(root, "calls"),
      manifest: Path.join(root, "my_app.manifest"),
      tags_cache: Path.join(root, "my_app.tags")
    }

    {:ok, config} = Config.from_keyword([debt_tags: [{Old, reason: "r"}]], root)
    %{app: app, config: config}
  end

  defp record(app, overrides \\ []) do
    call = %{
      caller: {A, :run, 0},
      callee: {Old, :go, 1},
      line: 2,
      kind: :remote_function,
      via_macro: false
    }

    Map.merge(
      %{
        file: "lib/a.ex",
        sha256: Calls.hash(File.read!(Path.join(app.root, "lib/a.ex"))),
        version: Calls.version(),
        compiled_at: System.os_time(),
        complete: true,
        modules: [],
        calls: [call, %{call | via_macro: true, line: 3}],
        errors: []
      },
      Map.new(overrides)
    )
  end

  defp run(app, config, manifest \\ %Manifest{}), do: Check.run(app, config, manifest, false)

  defp texts(result), do: Enum.map(result.messages, & &1.text)

  test "waits a moment for a record that is still being written", %{app: app, config: config} do
    record = record(app)

    ReadTrace.after_reads(1, fn -> Calls.write(app.calls_dir, record) end)

    result = run(app, config)
    ReadTrace.await_fired()

    assert ["debt: Old is tagged as debt (r) and has no ceiling yet: 2 call sites" <> _] =
             texts(result)

    assert %{"lib/a.ex" => %{compiled_at: _}} = result.files
  end

  test "does not wait for a record that was missing before and that nothing has compiled since",
       %{
         app: app,
         config: config
       } do
    first = run(app, config)
    assert ["debt: the calls in 1 file are not counted" <> _] = texts(first)
    manifest = %Manifest{files: first.files, missing: first.missing}
    assert Map.keys(manifest.missing) == ["lib/a.ex"]

    record = record(app)

    # A run that waited would read the records again, after its pause; it would then find this one.
    writer = ReadTrace.after_reads(2, fn -> Calls.write(app.calls_dir, record) end)
    assert ["debt: the calls in 1 file are not counted" <> _] = texts(run(app, config, manifest))
    refute ReadTrace.fired?()
    Process.exit(writer, :kill)
    :erlang.trace(self(), false, [:call])

    # Edited since, so it may have been compiled just now.
    File.touch!(Path.join(app.root, "lib/a.ex"), System.os_time(:second) + 5)
    ReadTrace.after_reads(1, fn -> Calls.write(app.calls_dir, record) end)
    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config, manifest))
    ReadTrace.await_fired()
  end

  test "waits for a missing record when another file was just compiled", %{
    app: app,
    config: config
  } do
    manifest = %Manifest{missing: run(app, config).missing}
    File.write!(Path.join(app.root, "lib/b.ex"), "defmodule B do\nend\n")
    b = %{file: "lib/b.ex", sha256: Calls.hash("defmodule B do\nend\n"), calls: []}
    :ok = Calls.write(app.calls_dir, record(app, b))
    record = record(app)

    ReadTrace.after_reads(1, fn -> Calls.write(app.calls_dir, record) end)

    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config, manifest))
    ReadTrace.await_fired()
  end

  test "a missing record is reported; an incomplete one is used", %{app: app, config: config} do
    assert ["debt: the calls in 1 file are not counted" <> _] = texts(run(app, config))

    :ok = Calls.write(app.calls_dir, record(app, complete: false))
    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config))
  end

  test "a file the tracer dropped a call of is reported, and no ceiling holds on its account", %{
    app: app,
    config: config
  } do
    # As many calls as the baseline has, at another place.
    rows = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1, ["lib/a.ex", "A.before/0", "Old"] => 2}
    :ok = Baseline.write(app.root, %Baseline{rule: :debt_calls, rows: rows})
    :ok = Calls.write(app.calls_dir, record(app))
    assert [holds] = texts(run(app, config))
    assert holds =~ "Its ceiling of 3 holds"

    :ok = Calls.write(app.calls_dir, record(app, errors: ["boom"]))
    result = Check.run(app, %{config | strict: true}, %Manifest{}, true)
    assert ["debt: some calls in 1 file are not counted" <> _, new] = texts(result)

    assert new =~
             "Whether its ceiling of 3 holds is not known: not every call in lib/a.ex is recorded."

    assert result.failed == 0
  end

  describe "a moved call, when another app of the umbrella has a file without a complete record" do
    setup %{tmp_dir: root, app: app, config: config} do
      for file <- ~w(apps/one/mix.exs apps/one/lib/a.ex apps/two/mix.exs apps/two/lib/b.ex) do
        File.mkdir_p!(Path.join(root, Path.dirname(file)))
        File.write!(Path.join(root, file), "")
      end

      one = %{
        app
        | dir: Path.join(root, "apps/one"),
          source_paths: ["apps/one/lib"],
          manifest: Path.join(root, "one.manifest")
      }

      rows = %{
        [".debt_ceiling.exs", "(tag)", "Old"] => 1,
        ["apps/one/lib/gone.ex", "A.x/0", "Old"] => 2
      }

      :ok = Baseline.write(root, %Baseline{rule: :debt_calls, rows: rows})
      empty = %{sha256: Calls.hash(""), compiled_at: 7}
      :ok = Calls.write(app.calls_dir, record(app, Map.put(empty, :file, "apps/one/lib/a.ex")))
      other = Map.merge(empty, %{file: "apps/two/lib/b.ex", calls: []})
      %{one: one, config: %{config | paths: ["apps"]}, other: other}
    end

    defp verdict(one, config, manifest \\ %Manifest{}) do
      result = run(one, config, manifest)
      assert [text] = texts(result)
      {text |> String.split("\n  ") |> List.last(), map_size(result.undecided)}
    end

    test "is undecided without a record", %{one: one, config: config} do
      assert verdict(one, config) ==
               {"Whether this raises its ceiling of 3 is not decided until apps/two/lib/b.ex compiles. If it stays " <>
                  "undecided, add the :debt_ceiling compiler and the tracer to that app.", 1}
    end

    test "holds with an incomplete record only if the file is known to rescue its failure", %{
      one: one,
      config: config,
      other: other
    } do
      :ok = Calls.write(one.calls_dir, record(one, Map.put(other, :complete, false)))
      seen = %{"apps/two/lib/b.ex" => %{compiled_at: other.compiled_at, private_tags: []}}
      :ok = Manifest.write(Path.join(one.root, "two.manifest"), %Manifest{files: seen})
      assert {"Whether this raises" <> _, 1} = verdict(one, config)

      :ok = Calls.write(one.calls_dir, record(one, Map.put(other, :complete, :rescued)))
      assert {"Its ceiling of 3 holds" <> _, 0} = verdict(one, config)
    end

    test "is not known with a record that lost calls, and is left to a later app too", %{
      one: one,
      config: config,
      other: other
    } do
      :ok = Calls.write(one.calls_dir, record(one, Map.put(other, :errors, ["boom"])))
      assert {"Whether its ceiling of 3 holds is not known" <> _, 1} = verdict(one, config)
    end

    test "is decided by a later app, once, in the same run of Mix only", %{
      one: one,
      config: config,
      other: other
    } do
      rows = %{
        [".debt_ceiling.exs", "(tag)", "Old"] => 1,
        ["apps/two/lib/b.ex", "A.x/0", "Old"] => 1
      }

      :ok = Baseline.write(one.root, %Baseline{rule: :debt_calls, rows: rows})
      config = %{config | strict: true}

      two = %{
        one
        | dir: Path.join(one.root, "apps/two"),
          source_paths: ["apps/two/lib"],
          manifest: Path.join(one.root, "two.manifest")
      }

      :ok = Calls.write(one.calls_dir, record(one, other))
      tag = %DebtCeiling.Tags.Tag{target: Old, reason: "r"}
      undecided = %{["apps/one/lib/a.ex", "A.run/0", "Old"] => {true, tag}}
      left = fn -> Manifest.read(one.manifest).undecided end

      :ok = Manifest.write(one.manifest, %Manifest{undecided: undecided})
      result = Check.run(two, config, %Manifest{}, false)

      assert [
               "debt: A.run/0 now calls Old (r).\n  This raises its ceiling 2 -> 3 (the tag counts as one)."
             ] =
               texts(result)

      # Warnings are errors for the app of the call, which is what counts.
      assert result.failed == 2
      assert left.() == %{}
      assert texts(Check.run(two, config, %Manifest{}, false)) == []

      :ok =
        Manifest.write(one.manifest, %Manifest{
          undecided: Map.new(undecided, &{elem(&1, 0), {false, tag}})
        })

      assert %{failed: 0, messages: [_]} = Check.run(two, config, %Manifest{}, true)

      earlier = %Manifest{undecided: undecided, vm: 1}
      term = {:debt_ceiling_manifest, Calls.version(), earlier}
      File.write!(one.manifest, :erlang.term_to_binary(term))
      assert %{failed: 0, messages: []} = Check.run(two, config, %Manifest{}, true)
      assert left.() == undecided
    end
  end

  test "a record of another package version is reported", %{app: app, config: config} do
    :ok = Calls.write(app.calls_dir, record(app, version: "0.0.0-other"))
    current = record(app)

    # Without waiting for it: only a compile renews it. A run that waited would read the records again.
    writer = ReadTrace.after_reads(2, fn -> Calls.write(app.calls_dir, current) end)

    assert ["debt: the calls in 1 file are not counted, as another version of debt_ceiling" <> _] =
             texts(run(app, config))

    refute ReadTrace.fired?()
    Process.exit(writer, :kill)
    :ok = Calls.write(app.calls_dir, current)
    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config))
  end

  test "a file counts as just compiled once for each compile", %{app: app, config: config} do
    rows = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1, ["lib/a.ex", "A.run/0", "Old"] => 2}
    :ok = Baseline.write(app.root, %Baseline{rule: :debt_calls, rows: rows})
    :ok = Calls.write(app.calls_dir, record(app))

    assert %{messages: [], known: 2, compiled?: true, files: files} = run(app, config)
    manifest = %Manifest{files: files}
    assert %{messages: [], known: 0, compiled?: false} = run(app, config, manifest)

    :ok = Calls.write(app.calls_dir, record(app))
    assert %{known: 2, compiled?: true} = run(app, config, manifest)
  end

  # Nothing is taken over from the run before but what it printed once: the known calls, and what is overdue.
  test "a run after a compile that did nothing notices every change", %{app: app, config: config} do
    source = Path.join(app.root, "lib/a.ex")
    record = record(app)
    rows = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1, ["lib/a.ex", "A.run/0", "Old"] => 2}
    baseline = %Baseline{rule: :debt_calls, rows: rows}
    [call | _] = record.calls
    untagged = %{call | callee: {New, :go, 1}}
    record = %{record | calls: [untagged | record.calls]}

    reset = fn ->
      File.write!(source, "defmodule A do\nend\n")
      File.touch!(source, 1_700_000_000)
      :ok = Calls.write(app.calls_dir, record)
      :ok = Baseline.write(app.root, baseline)
    end

    unchanged = config
    reset.()
    manifest = %Manifest{files: run(app, config).files}
    {:ok, tagged} = Config.from_keyword([debt_tags: [{New, reason: "n"}]], app.root)
    path = Calls.record_path(app.calls_dir, "lib/a.ex")
    not_counted = "debt: the calls in 1 file are not counted"

    changes = [
      {"a call", fn -> Calls.write(app.calls_dir, %{record | calls: [call | record.calls]}) end,
       config, "debt: A.run/0 now calls Old"},
      {"the record gone", fn -> File.rm(path) end, config, not_counted},
      {"the record cut short", fn -> File.write(path, binary_part(File.read!(path), 0, 99)) end,
       config, not_counted},
      {"its calls of another shape",
       fn -> Calls.write(app.calls_dir, %{record | calls: [%{callee: {Old, :go, 1}}]}) end,
       config, not_counted},
      {"the source, of the same size and time",
       fn ->
         File.write!(source, "defmodule B do\nend\n")
         File.touch!(source, 1_700_000_000)
       end, config, not_counted},
      {"the baseline",
       fn ->
         Baseline.write(app.root, %{
           baseline
           | rows: Map.delete(rows, ["lib/a.ex", "A.run/0", "Old"])
         })
       end, config, "debt: A.run/0 now calls Old"},
      {"the baseline gone", fn -> File.rm(Baseline.path(app.root, :debt_calls)) end, config,
       "debt: Old is tagged as debt"},
      {"the config's tags", fn -> :ok end, tagged, "debt: New is tagged as debt"}
    ]

    for {name, change, config, expected} <- changes do
      reset.()
      assert texts(run(app, unchanged, manifest)) == []
      change.()
      assert [text | _] = texts(run(app, config, manifest))
      assert String.starts_with?(text, expected), "#{name}: #{text}"
    end
  end

  describe "an overdue tag" do
    setup %{tmp_dir: root, app: app} do
      # Whatever would fail a new call's compile.
      {:ok, config} =
        Config.from_keyword(
          [
            debt_tags: [
              {Old, reason: "r", until: ~D[2027-06-30], strict: true, on_due: :fail},
              {{A, :unused, 0}, reason: "r", until: ~D[2027-06-30]}
            ],
            strict: true,
            deadlines: [on_due: :fail]
          ],
          root
        )

      rows = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1, ["lib/a.ex", "A.run/0", "Old"] => 2}
      :ok = Baseline.write(app.root, %Baseline{rule: :debt_calls, rows: rows})
      :ok = Calls.write(app.calls_dir, record(app))
      %{config: config}
    end

    defp overdue(app, config, today, manifest \\ %Manifest{}) do
      result = Check.run(app, config, manifest, true, today)
      {Enum.filter(result.messages, &(&1.text =~ "overdue")), result}
    end

    test "is printed for the calls in files just compiled, known ones too, and fails nothing", %{
      app: app,
      config: config
    } do
      # The day itself is not overdue.
      assert {[], %{known: 2}} = overdue(app, config, ~D[2027-06-30])

      assert {[message], %{known: 2, failed: 0, files: files}} =
               overdue(app, config, ~D[2027-07-02])

      assert message.text ==
               "debt: A.run/0 calls Old (2 times), overdue since 2027-06-30 (2 days): r."

      assert message.severity == :warning
      assert message.places == [{"lib/a.ex", 2}, {"lib/a.ex", 3}]

      assert {[], _} = overdue(app, config, ~D[2027-07-02], %Manifest{files: files})
    end

    test "is printed for a new call too, and with a baseline that cannot be read", %{
      app: app,
      config: config
    } do
      rows = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1}
      :ok = Baseline.write(app.root, %Baseline{rule: :debt_calls, rows: rows})
      assert {[_], %{failed: 2, messages: messages}} = overdue(app, config, ~D[2027-07-02])
      # The new call comes last.
      assert [_, new] = messages
      assert new.text =~ "A.run/0 now calls Old (r, due 2027-06-30)"

      File.write!(Path.join(app.root, ".debt_ceiling/debt_calls.txt"), "<<<<<<< HEAD\n")
      assert {[_], %{messages: messages}} = overdue(app, config, ~D[2027-07-02])
      assert Enum.any?(messages, &(&1.text =~ "merge conflict markers"))
    end
  end

  test "of more than ten overdue lines the rest is a number, and has its diagnostics", %{
    app: app
  } do
    modules = for i <- 1..13, do: Module.concat(Old, "M#{i}")

    # The last one fails the run, and the one before it is the oldest.
    tags =
      for {module, i} <- Enum.with_index(modules, 1) do
        until = if i == 12, do: ~D[2026-01-01], else: ~D[2027-06-30]
        {module, [reason: "r", until: until] ++ if(i == 13, do: [on_due: :fail], else: [])}
      end

    {:ok, config} = Config.from_keyword([debt_tags: tags], app.root)

    calls =
      for {module, i} <- Enum.with_index(modules, 1), caller <- [:a, :b] do
        %{
          caller: {A, caller, 0},
          callee: {module, :go, 1},
          line: i,
          kind: :remote_function,
          via_macro: false
        }
      end

    :ok = Calls.write(app.calls_dir, record(app, calls: calls))
    result = Check.run(app, config, %Manifest{}, false, ~D[2027-07-02])
    overdue = Enum.filter(result.messages, &(&1.text =~ "overdue"))
    {printed, silent} = Enum.split_with(overdue, & &1.print?)

    assert [
             "debt: 2 calls of Old.M13 in lib/a.ex, overdue since" <> _,
             "debt: 2 calls of Old.M12" <> _ | _
           ] =
             Enum.map(printed, & &1.text)

    assert length(printed) == 11

    assert List.last(printed).text ==
             "debt: and 6 more calls of overdue tags: run mix debt_ceiling"

    assert length(silent) == 3
    assert length(Enum.flat_map(overdue, & &1.places)) == 26
  end

  test "the debt rule's name, tier, paths and options apply", %{app: app, config: config} do
    :ok = Calls.write(app.calls_dir, record(app))
    row = %{[".debt_ceiling.exs", "(tag)", "Old"] => 1}
    :ok = Baseline.write(app.root, %Baseline{rule: :owed, rows: row})

    rule = fn fields ->
      [name: :owed, source: DebtCeiling.Sources.DebtTags, policy: :ceiling, tier: :hard]
      |> Keyword.merge(fields)
      |> Rule.new()
    end

    assert [text] = texts(run(app, %{config | rules: [rule.([])]}))
    assert text =~ "This raises its ceiling 1 -> 3 (the tag counts as one); CI refuses the rise."

    assert [text] = texts(run(app, %{config | rules: [rule.(tier: :reviewed)]}))
    assert text =~ ~r/1 -> 3 \(the tag counts as one\)\.\z/

    assert [text] =
             texts(run(app, %{config | rules: [rule.(opts: [count_macro_generated: false])]}))

    assert text =~ "1 -> 2 (the tag counts as one);"

    assert texts(run(app, %{config | rules: [rule.(paths: ["src"])]})) == []
  end
end
