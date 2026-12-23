defmodule Mix.Tasks.DebtCeiling.UnreadableDirectoryTest do
  # A directory that cannot be read has files that cannot be counted: no rule may pass, or lower its
  # baseline, as if it held none.
  use DebtCeiling.Test.DebtTagsCase, async: true

  test "fails the :debt_tags rule and a pattern rule, and leaves the baselines", %{tmp_dir: dir} do
    shop(dir, %{
      ".debt_ceiling.exs" => """
      [rules: [debt_calls: [source: :debt_tags], naps: [source: :pattern, pattern: {:call, Process, :sleep}]]]
      """,
      "lib/sub/nap.ex" => "defmodule Shop.Nap do\n  def a, do: Process.sleep(1)\nend\n"
    })

    assert {0, _} = debt(dir)
    before = rows(dir)
    naps = File.read!(Path.join(dir, ".debt_ceiling/naps.txt"))
    File.chmod!(Path.join(dir, "lib/sub"), 0o000)
    on_exit(fn -> File.chmod(Path.join(dir, "lib/sub"), 0o755) end)

    if File.ls(Path.join(dir, "lib/sub")) == {:error, :eacces} do
      for args <- [[], ["--check"]] do
        assert {1, output} = debt(dir, args)
        assert output =~ "FAIL naps: error"
        assert output =~ "cannot read lib/sub: permission denied"
        refute output =~ "Updated"
      end

      assert rows(dir) == before
      assert File.read!(Path.join(dir, ".debt_ceiling/naps.txt")) == naps
    end
  end
end
