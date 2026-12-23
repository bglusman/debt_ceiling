defmodule DebtCeiling.Test.TmpDir do
  @moduledoc false
  # A setup that gives each test an empty `tmp_dir` of its own, removed afterwards. ExUnit's `:tmp_dir` has
  # the same path in every VM and is emptied when a test starts, so two runs of the suite side by side
  # delete each other's files.

  @doc "Use as `setup {DebtCeiling.Test.TmpDir, :unique}`."
  def unique(_context) do
    name = "debt_ceiling_#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(Path.expand(System.tmp_dir!()), name)
    File.mkdir_p!(dir)
    # The resolved path, as the compiler reports it: a macOS temp dir is a symlink.
    {resolved, 0} = System.cmd("pwd", ["-P"], cd: dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: String.trim_trailing(resolved, "\n")}
  end
end
