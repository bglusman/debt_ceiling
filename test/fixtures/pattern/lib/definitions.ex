defmodule Fixture.Definitions do
  def send(pid, msg) when is_pid(pid), do: {pid, msg}
  defdelegate spawn(fun), to: Fixture.Other
  defguard is_small(x) when is_integer(x) and x < 10
  def defaults(x \\ Application.get_env(:app, :k)), do: x
  def kernel_default(x \\ inspect(:a)), do: x
end
