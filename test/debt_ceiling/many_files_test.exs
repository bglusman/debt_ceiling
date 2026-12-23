defmodule DebtCeiling.ManyFilesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.ManyFiles

  setup {DebtCeiling.Test.TmpDir, :unique}

  test "map/2 keeps the order, of few and of many" do
    for n <- [0, 1, 7, 100, 1_001] do
      list = Enum.to_list(1..n//1)
      assert ManyFiles.map(list, &(&1 * 2)) == Enum.map(list, &(&1 * 2))
    end
  end

  test "map/2 shares the work of many between processes" do
    assert [_] = Enum.uniq(ManyFiles.map([1, 2], fn _ -> self() end))
    pids = Enum.uniq(ManyFiles.map(Enum.to_list(1..1_000), fn _ -> self() end))
    assert System.schedulers_online() == 1 or length(pids) > 1
  end

  test "read/1 and stat/1 are File.read/1 and File.stat/2 with POSIX times", %{tmp_dir: dir} do
    file = Path.join(dir, "a file é.ex")
    File.write!(file, "é\r\n\0")

    assert ManyFiles.read(file) == {:ok, "é\r\n\0"}
    assert ManyFiles.stat(file) == File.stat(file, time: :posix)

    for path <- [Path.join(dir, "none"), dir, Path.join(file, "below"), "nul\0"] do
      assert ManyFiles.read(path) == File.read(path)
      assert ManyFiles.stat(path) == File.stat(path, time: :posix)
    end

    paths = [Path.join(dir, "none"), file]
    assert ManyFiles.stats(paths) == Enum.map(paths, &{&1, ManyFiles.stat(&1)})
  end
end
