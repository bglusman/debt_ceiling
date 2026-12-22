# Rendered output is asserted as plain text, so colour is off whatever the terminal.
Application.put_env(:elixir, :ansi_enabled, false)

ExUnit.start()
