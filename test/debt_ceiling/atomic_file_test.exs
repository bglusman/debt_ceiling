defmodule DebtCeiling.AtomicFileTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.AtomicFile

  setup {DebtCeiling.Test.TmpDir, :unique}

  test "writes iodata, replacing the file, and leaves no temp file", %{tmp_dir: dir} do
    path = Path.join(dir, "f.etf")
    assert AtomicFile.write(path, ["a", ?b, ["c"]]) == :ok
    assert File.read!(path) == "abc"
    assert AtomicFile.write(path, "new") == :ok
    assert File.read!(path) == "new"
    assert File.ls!(dir) == ["f.etf"]
  end

  test "a failed write is an error string and removes its temp file", %{tmp_dir: dir} do
    path = Path.join(dir, "taken")
    File.mkdir_p!(Path.join(path, "child"))

    assert {:error, message} = AtomicFile.write(path, "x")
    assert is_binary(message)
    assert message != ""
    assert File.ls!(dir) == ["taken"]
  end

  test "a missing directory is an error, not a raise", %{tmp_dir: dir} do
    assert {:error, message} = AtomicFile.write(Path.join([dir, "no", "f"]), "x")
    assert message =~ "no such file or directory"
  end

  test "the temp file sits beside the target and names the OS process" do
    temp = AtomicFile.temp_path("/a/b/f.txt")
    assert Path.dirname(temp) == "/a/b"
    assert Path.basename(temp) =~ ~r/\A\.f\.txt\.#{System.pid()}\.[0-9]+\.tmp\z/
    assert AtomicFile.temp_path("/a/b/f.txt") != temp
  end

  test "temp?/2 matches the target's temp names only" do
    assert AtomicFile.temp?("f.txt", Path.basename(AtomicFile.temp_path("/d/f.txt")))
    assert AtomicFile.temp?("f.txt", ".f.txt.123.456.tmp")
    # The name an earlier version used, without the OS pid.
    assert AtomicFile.temp?("f.txt", ".f.txt.123.tmp")

    for name <- [
          ".f.txt.tmp",
          ".f.txt.x.tmp",
          ".f.txt.txt.1.tmp",
          ".g.txt.1.tmp",
          "f.txt",
          ".fxtxt.1.tmp"
        ],
        do: refute(AtomicFile.temp?("f.txt", name), name)
  end
end
