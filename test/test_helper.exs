# Rendered output is asserted as plain text, so colour is off whatever the terminal.
Application.put_env(:elixir, :ansi_enabled, false)

# `chmod 000` does not keep root (a container, some CI) from reading a directory, so the tests of a
# directory that cannot be read cannot run as it. They are excluded, which the run's summary shows
# ("N excluded"), rather than passing without testing anything.
unreadable =
  Path.join(System.tmp_dir!(), "debt_ceiling_unreadable_#{System.unique_integer([:positive])}")

File.mkdir_p!(unreadable)
File.chmod!(unreadable, 0o000)
blocks_reads? = File.ls(unreadable) == {:error, :eacces}
File.chmod!(unreadable, 0o755)
File.rm_rf!(unreadable)

if blocks_reads? do
  ExUnit.start()
else
  IO.puts(
    "Running as a user that can read any directory: tests tagged :unreadable_dir are excluded."
  )

  ExUnit.start(exclude: [:unreadable_dir])
end
