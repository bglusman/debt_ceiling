defmodule DebtCeiling.Compiler.CheckTest do
  # Runs the check on records written by hand. The compiled modules are this package's own, which have no
  # tags; the tags come from the config.
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Calls, Config, Rule}
  alias DebtCeiling.Compiler.{App, Check, Manifest}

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

    task =
      Task.async(fn ->
        Process.sleep(60)
        Calls.write(app.calls_dir, record)
      end)

    result = run(app, config)
    assert Task.await(task) == :ok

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

    late = fn ->
      Task.async(fn ->
        Process.sleep(200)
        Calls.write(app.calls_dir, record)
      end)
    end

    task = late.()
    assert ["debt: the calls in 1 file are not counted" <> _] = texts(run(app, config, manifest))
    assert Task.await(task) == :ok

    # Edited since, so it may have been compiled just now.
    :ok = Calls.delete(app.calls_dir, ["lib/a.ex"])
    File.touch!(Path.join(app.root, "lib/a.ex"), System.os_time(:second) + 5)
    task = late.()
    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config, manifest))
    assert Task.await(task) == :ok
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

    task =
      Task.async(fn ->
        Process.sleep(60)
        Calls.write(app.calls_dir, record)
      end)

    assert ["debt: Old is tagged as debt" <> _] = texts(run(app, config, manifest))
    assert Task.await(task) == :ok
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
    result = Check.run(app, %{config | warnings: :compiler}, %Manifest{}, true)
    assert ["debt: some calls in 1 file are not counted" <> _, new] = texts(result)

    assert new =~
             "Whether its ceiling of 3 holds is not known: not every call in lib/a.ex is recorded."

    assert result.failed == 0
  end

  test "a record of another package version is reported", %{app: app, config: config} do
    :ok = Calls.write(app.calls_dir, record(app, version: "0.0.0-other"))
    assert ["debt: the calls in 1 file are not counted" <> _ | _] = texts(run(app, config))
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
    assert text =~ "This raises its ceiling 1 -> 3; CI refuses the rise."

    assert [text] = texts(run(app, %{config | rules: [rule.(tier: :reviewed)]}))
    assert text =~ ~r/1 -> 3\.\z/

    assert [text] =
             texts(run(app, %{config | rules: [rule.(opts: [count_macro_generated: false])]}))

    assert text =~ "1 -> 2;"

    assert texts(run(app, %{config | rules: [rule.(paths: ["src"])]})) == []
  end
end
