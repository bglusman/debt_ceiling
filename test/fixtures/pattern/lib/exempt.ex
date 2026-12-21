defmodule Fixture.Exempt do
  # seam: the config module
  def above, do: Application.get_env(:app, :a)
  # seam: too far away

  def far, do: Application.get_env(:app, :c)
  # an unrelated comment
  def plain, do: Application.get_env(:app, :d)
end
