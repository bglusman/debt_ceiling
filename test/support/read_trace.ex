defmodule DebtCeiling.Test.ReadTrace do
  @moduledoc false
  # Lets a test act at a given moment of `DebtCeiling.Calls.outlines/4` waiting for records, without
  # guessing it with a sleep: a process that runs `fun` once the calling process has read the records
  # `reads` times (each read has returned).

  alias DebtCeiling.Calls

  @doc "Starts the process; it sends `:fired` to the caller after running `fun`."
  @spec after_reads(pos_integer(), (-> term())) :: pid()
  def after_reads(reads, fun) do
    owner = self()
    :erlang.trace_pattern({Calls, :outlines, 4}, [{:_, [], [{:return_trace}]}], [:local])

    tracer =
      spawn(fn ->
        count(reads)

        # The reader stands still meanwhile: it looks a limited number of times, and `fun` may be slow.
        true = :erlang.suspend_process(owner)
        fun.()
        true = :erlang.resume_process(owner)
        send(owner, {__MODULE__, :fired})
      end)

    1 = :erlang.trace(owner, true, [:call, {:tracer, tracer}])
    tracer
  end

  @doc "Whether `fun` has run."
  @spec fired?() :: boolean()
  def fired? do
    receive do
      {__MODULE__, :fired} -> true
    after
      0 -> false
    end
  end

  @doc "Waits until `fun` has run."
  @spec await_fired() :: :ok
  def await_fired do
    receive do
      {__MODULE__, :fired} -> :ok
    after
      5_000 -> raise "the reads did not happen"
    end
  end

  defp count(0), do: :ok

  defp count(reads) do
    receive do
      {:trace, _pid, :return_from, {Calls, :outlines, 4}, _value} -> count(reads - 1)
    end
  end
end
