defmodule Fixture.ConfigReads do
  alias Application, as: App
  import Application

  @default Application.get_env(:app, :default)

  @spec direct(atom()) :: Application.app()
  def direct(key), do: Application.get_env(:app, key)
  def aliased(key), do: App.get_env(:app, key)
  def imported(key), do: get_env(:app, key)
  def three(key), do: Application.get_env(:app, key, nil)
  def piped(key), do: :app |> Application.get_env(key)
  def captured, do: &Application.get_env/2
  def fetch(key, b \\ nil), do: {Application.fetch_env(:app, key), b}
  def other, do: System.get_env("HOME")
  def captured_import, do: &get_env/2
end
