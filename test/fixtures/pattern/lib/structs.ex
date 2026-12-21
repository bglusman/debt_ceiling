defmodule Fixture.Structs do
  alias Fixture.User

  def build, do: %User{name: "a"}
  def match(%Fixture.User{} = user), do: user
  def new, do: User.new()
  def update(user), do: %User{user | name: "b"}
  def other, do: %Fixture.Other{}
  @spec typed() :: %User{}
  def typed, do: :ok
end
