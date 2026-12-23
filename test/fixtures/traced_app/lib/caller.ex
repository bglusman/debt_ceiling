defmodule DebtCeiling.Fixtures.Traced.Caller do
  @moduledoc "Calls the target every way the tracer records (and the ways it ignores)."

  @behaviour DebtCeiling.Fixtures.Traced.Target
  use DebtCeiling.Fixtures.Traced.Target
  import DebtCeiling.Fixtures.Traced.Target, only: [fun: 1, mac: 1]
  require DebtCeiling.Fixtures.Traced.Target
  alias DebtCeiling.Fixtures.Traced.Target

  @body Target.fun(:body)

  @impl true
  def run, do: @body

  @spec update(%Target{}) :: %Target{}
  def update(t), do: t

  def remote, do: Target.fun(1)
  def imported, do: fun(2)
  def remote_capture, do: &Target.fun/1
  def imported_capture, do: &fun/1
  def new_struct, do: %Target{a: 3}
  def remote_macro, do: Target.mac(4)
  def imported_macro, do: mac(5)
  def default_args, do: Target.defaults(6)
  def kept, do: Target.kept(7)
  def generated, do: Target.generated(8)
end

defmodule DebtCeiling.Fixtures.Traced.Second do
  @moduledoc "A second module in the same file, with a nested one."

  def call, do: DebtCeiling.Fixtures.Traced.Target.fun(9)

  defmodule Nested do
    @moduledoc false
    def call, do: DebtCeiling.Fixtures.Traced.Target.fun(10)
  end
end
