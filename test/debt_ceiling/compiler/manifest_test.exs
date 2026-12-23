defmodule DebtCeiling.Compiler.ManifestTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Compiler.Manifest
  alias Mix.Task.Compiler.Diagnostic

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp manifest do
    %Manifest{
      files: %{"lib/a.ex" => %{compiled_at: 7, private_tags: [{3, "one/1"}]}},
      missing: %{"lib/b.ex" => 8, "lib/c.ex" => nil},
      undecided: %{
        ["lib/a.ex", "A.run/0", "Old"] => {true, %DebtCeiling.Tags.Tag{target: Old}},
        ["lib/a.ex", "A.run/0", "Late"] => {false, nil}
      },
      source_paths: ["lib"],
      diagnostics: [
        %Diagnostic{
          compiler_name: "debt_ceiling",
          file: "/project/lib/a.ex",
          message: "m",
          position: 3,
          severity: :warning
        }
      ]
    }
  end

  test "round-trips, creating the directory", %{tmp_dir: dir} do
    path = Path.join(dir, "apps/my_app.manifest")
    assert Manifest.write(path, manifest()) == :ok
    read = Manifest.read(path)
    assert %{read | vm: nil} == manifest()
    assert Manifest.this_vm?(read)
    refute Manifest.this_vm?(%{read | vm: read.vm - 1})
    refute Manifest.this_vm?(%Manifest{})
  end

  test "a missing, corrupt or foreign manifest reads as empty", %{tmp_dir: dir} do
    path = Path.join(dir, "my_app.manifest")
    version = DebtCeiling.Calls.version()
    shaped = &:erlang.term_to_binary({:debt_ceiling_manifest, version, &1})
    assert Manifest.read(path) == %Manifest{}

    for content <- [
          "corrupt",
          :erlang.term_to_binary(:other),
          :erlang.term_to_binary({:debt_ceiling_manifest, "0.0.0-other", manifest()}),
          :erlang.term_to_binary({:debt_ceiling_manifest, version, %{files: 1}}),
          # The struct as another state of this version's code wrote it.
          shaped.(Map.delete(manifest(), :missing)),
          shaped.(Map.put(manifest(), :extra, 1)),
          shaped.(%{manifest() | files: []}),
          shaped.(%{manifest() | files: %{"lib/a.ex" => %{compiled_at: 7}}}),
          shaped.(%{manifest() | missing: nil}),
          shaped.(%{manifest() | source_paths: "lib"}),
          shaped.(%{manifest() | no_docs: nil}),
          shaped.(%{manifest() | undecided: [["lib/a.ex", "A.run/0", "Old"]]}),
          shaped.(%{manifest() | undecided: %{["lib/a.ex"] => nil}}),
          shaped.(%{manifest() | undecided: %{["lib/a.ex"] => {true, :tag}}}),
          shaped.(%{manifest() | diagnostics: %{}})
        ] do
      File.write!(path, content)
      assert Manifest.read(path) == %Manifest{}
    end
  end

  test "a manifest that cannot be written is an error, not a raise", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "file"), "")
    assert {:error, message} = Manifest.write(Path.join(dir, "file/my_app.manifest"), manifest())
    assert is_binary(message)
  end
end
