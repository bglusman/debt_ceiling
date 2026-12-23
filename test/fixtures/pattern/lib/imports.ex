defmodule Fixture.Only do
  import Application, only: [fetch_env: 2]

  def a, do: get_env(:app, :k)
  def b, do: fetch_env(:app, :k)
end

defmodule Fixture.Except do
  import Application, except: [get_env: 2]

  def a, do: get_env(:app, :k)
  def b, do: get_env(:app, :k, 1)
end

defmodule Fixture.Lexical do
  def a do
    import Application
    get_env(:app, :k)
  end

  def b, do: get_env(:app, :k)
end
