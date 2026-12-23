defmodule DebtCeiling.Compiler.AppTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Compiler.App
  alias DebtCeiling.{Config, Rule}

  setup {DebtCeiling.Test.TmpDir, :unique}

  setup %{tmp_dir: root} do
    for file <- ~w(apps/a/lib/one.ex apps/a/lib/sub/two.ex apps/a/lib/run.exs apps/a/support/s.ex
                   apps/ab/lib/other.ex) do
      path = Path.join(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    :ok
  end

  defp app(root, source_paths) do
    %App{
      name: :a,
      root: root,
      dir: Path.join(root, "apps/a"),
      source_paths: source_paths,
      calls_dir: "",
      manifest: "",
      tags_cache: ""
    }
  end

  defp files(root, source_paths, config) do
    {:ok, config} = Config.from_keyword(config, root)
    rule = Rule.new(name: :r, source: S, policy: :ceiling, tier: :hard)
    app = app(root, source_paths)
    files = App.files(app, config, rule)
    # Listing the paths beforehand saves a walk and changes nothing.
    assert App.files(app, config, rule, App.listed(app)) == files
    files
  end

  test "files/4 are those both the app compiles and the rule counts", %{tmp_dir: root} do
    lib = ["apps/a/lib/one.ex", "apps/a/lib/sub/two.ex"]

    assert files(root, ["apps/a/lib", "apps/a/support"], []) == lib
    assert files(root, ["apps/a/lib"], paths: ["apps"]) == lib
    assert files(root, ["apps/a/lib"], paths: ["."]) == lib
    assert files(root, ["apps/a/lib"], paths: ["apps", "apps/a"]) == lib
    assert files(root, ["apps/a/lib"], paths: ["apps/a/lib/sub/"]) == ["apps/a/lib/sub/two.ex"]
    assert files(root, ["apps/a/lib"], paths: ["apps/a/lib/one.ex"]) == ["apps/a/lib/one.ex"]
    assert files(root, ["apps/a/lib"], exclude: ["apps/a/lib/sub"]) == ["apps/a/lib/one.ex"]
    assert files(root, ["apps/a/lib"], paths: ["apps/ab/lib"]) == []
    assert files(root, [""], paths: ["apps/ab"]) == ["apps/ab/lib/other.ex"]
  end

  test "source?/2 compares whole path segments", %{tmp_dir: root} do
    app = app(root, ["apps/a/lib"])
    assert App.source?(app, "apps/a/lib/one.ex")
    refute App.source?(app, "apps/a/library/one.ex")
    refute App.source?(app, "apps/ab/lib/other.ex")
  end

  test "siblings/1 are the umbrella's other apps", %{tmp_dir: root} do
    File.write!(Path.join(root, "apps/ab/mix.exs"), "")
    File.write!(Path.join(root, "apps/a/mix.exs"), "")
    File.mkdir_p!(Path.join(root, "apps/not_an_app"))

    app = app(root, ["apps/a/lib"])
    assert App.siblings(app) == ["ab"]
    assert App.undeclared(app) == ["ab"]

    manifest = Path.join(root, "manifests/a.manifest")
    File.mkdir_p!(Path.dirname(manifest))
    assert App.other_manifests(%{app | manifest: manifest}) == []

    for name <- ["a", "ab", "gone"],
        do: File.write!(Path.join(root, "manifests/#{name}.manifest"), "")

    assert App.other_manifests(%{app | manifest: manifest}) ==
             [Path.join(root, "manifests/ab.manifest")]

    assert App.siblings(%{app | dir: root}) == []
  end

  test "uncompiled/3 waits for the app a file is in, or for all when it is in none", %{
    tmp_dir: root
  } do
    for name <- ["a", "ab", "b"], do: write_mix_exs(root, name)
    app = app(root, ["apps/a/lib"])
    own = "apps/a/support/s.ex"
    ab = "apps/ab/test/t.ex"
    root_file = "shared/x.ex"
    files = [own, ab, "apps/ab/lib/other.ex", root_file]

    assert App.uncompiled(app, files, %{}) == [own]
    assert App.uncompiled(app, files, %{"ab" => ["apps/ab/lib"]}) == [own, ab]
    checked = %{"ab" => ["apps/ab/lib"], "b" => []}
    assert App.uncompiled(app, files, checked) == [own, ab, root_file]
    assert App.uncompiled(app, files, %{checked | "b" => ["shared"]}) == [own, ab]

    # One app, at the root.
    assert App.uncompiled(%{app | dir: root}, ["test/x.ex"], %{}) == ["test/x.ex"]
  end

  defp write_mix_exs(root, name) do
    File.mkdir_p!(Path.join([root, "apps", name]))
    File.write!(Path.join([root, "apps", name, "mix.exs"]), "")
  end

  test "current/0 is the Mix project, with its files under _build", %{} do
    app = App.current()
    assert %App{name: :debt_ceiling, source_paths: ["lib", "test/support"]} = app
    assert app.root == app.dir
    assert Path.basename(app.manifest) == "debt_ceiling.manifest"
    assert Path.dirname(Path.dirname(app.manifest)) == Path.dirname(app.calls_dir)
    assert App.siblings(app) == []
    assert {App, beam} = List.keyfind(App.modules(app), App, 0)
    assert File.regular?(beam)
    assert [{Jason, _beam, "jason"}] = App.dep_modules(app, [Jason, Enum, :lists, App])
  end
end
