defmodule Fixture.Outer do
  alias Fixture.{Structs, Other}

  defmodule Inner do
    alias Application, as: Cfg

    def read, do: Cfg.get_env(:app, :k)
    def self_struct, do: %__MODULE__{}
  end

  alias __MODULE__.Inner, as: In

  def outside, do: Cfg.get_env(:app, :k)
  def nested_alias, do: Inner.x()
  def module_alias, do: In.y()
  def multi, do: {Structs.a(), Other.b()}
  def ets, do: :ets.new(:t, [])
end
