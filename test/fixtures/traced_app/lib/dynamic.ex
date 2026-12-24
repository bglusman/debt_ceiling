defmodule DebtCeiling.Fixtures.Traced.Dynamic do
  @moduledoc "Calls the target through apply/3 and Function.capture/3, as literally as it can and not."

  alias DebtCeiling.Fixtures.Traced.Target
  require DebtCeiling.Fixtures.Traced.Target

  @body apply(Target, :fun, [:body])

  def body, do: @body

  def plain, do: apply(Target, :fun, [1])
  def kernel, do: Kernel.apply(Target, :fun, [2])
  def erlang, do: :erlang.apply(Target, :fun, [3])
  def piped, do: Target |> apply(:fun, [4])
  def full_name, do: apply(DebtCeiling.Fixtures.Traced.Target, :defaults, [5, 6])
  def two_on_a_line, do: {apply(Target, :fun, [7]), apply(Target, :defaults, [8])}
  def empty_list, do: apply(Target, :fun, [])
  def with_tail, do: apply(Target, :fun, [9 | []])
  def self, do: apply(__MODULE__, :plain, [])
  def capture, do: Function.capture(Target, :fun, 1)
  def macro, do: Target.dynamic(10)
  def generated, do: Target.dynamic_generated(14)
  def lambda, do: fn x -> apply(Target, :fun, [x]) end

  def runtime_module(module), do: apply(module, :fun, [11])
  def runtime_function(fun), do: apply(Target, fun, [12])
  def runtime_args(args), do: apply(Target, :fun, args)
  def runtime_tail(rest), do: apply(Target, :fun, [13 | rest])
  def runtime_arity(arity), do: Function.capture(Target, :fun, arity)
  def ordinary_capture, do: &Target.fun/1
end
