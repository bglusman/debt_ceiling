defmodule Fixture.Process do
  alias Process, as: P

  def put, do: Process.put(:a, 1)
  def aliased, do: P.put(:b, 2)
  def one_arg, do: Process.put(:c)
  def get, do: Process.get(:a)
end
