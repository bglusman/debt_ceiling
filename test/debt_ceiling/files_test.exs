defmodule DebtCeiling.FilesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Files, Rule}

  @moduletag :tmp_dir

  defp touch(dir, rel) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
  end

  defp config(dir, fields), do: struct!(Config, [root: dir] ++ fields)

  defp rule(fields),
    do: Rule.new([name: :r, source: __MODULE__, policy: :ceiling, tier: :hard] ++ fields)

  test "uses the config paths and returns sorted relative paths", %{tmp_dir: dir} do
    for f <- ["lib/b.ex", "lib/a.ex", "lib/sub/c.exs", "lib/readme.md", "test/t.exs"],
        do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([])) ==
             ["lib/a.ex", "lib/b.ex", "lib/sub/c.exs"]
  end

  test "rule paths replace config paths", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "test/t.exs"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule(paths: ["test"])) == ["test/t.exs"]
  end

  test "config and rule excludes are unioned", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/gen/b.ex", "lib/c_gen.ex", "lib/keep.ex"], do: touch(dir, f)

    cfg = config(dir, paths: ["lib"], exclude: ["lib/gen"])

    assert Files.for_rule(cfg, rule(exclude: ["lib/*_gen.ex"])) == ["lib/a.ex", "lib/keep.ex"]
  end

  test "a directory prefix removes everything under it but not look-alike siblings", %{
    tmp_dir: dir
  } do
    for f <- ["lib/gen/a.ex", "lib/gen/deep/b.ex", "lib/generated.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["lib/gen/"]), rule([])) ==
             ["lib/generated.ex"]
  end

  test "a glob exclude matches against the relative path", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/x/b_test.ex"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"], exclude: ["**/*_test.ex"]), rule([])) ==
             ["lib/a.ex"]
  end

  test "paths with spaces and glob characters in the root work", %{tmp_dir: dir} do
    root = Path.join(dir, "my [proj] {x}")
    touch(root, "my lib/a b.ex")

    assert Files.for_rule(config(root, paths: ["my lib"]), rule([])) == ["my lib/a b.ex"]
  end

  test "a custom glob selects other files", %{tmp_dir: dir} do
    for f <- ["lib/a.ex", "lib/b.md"], do: touch(dir, f)

    assert Files.for_rule(config(dir, paths: ["lib"]), rule([]), "**/*.md") == ["lib/b.md"]
  end

  test "a missing configured path yields []", %{tmp_dir: dir} do
    assert Files.for_rule(config(dir, paths: ["nope"]), rule([])) == []
  end
end
