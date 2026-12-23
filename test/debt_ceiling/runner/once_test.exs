defmodule DebtCeiling.Runner.OnceTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Runner.Once

  test "calls a function once for each key in a run, and each time without one" do
    call = fn value -> fn -> send(self(), value) end end

    for _run <- 1..2 do
      result =
        Once.scope(fn once ->
          assert Once.run(once, :a, call.(1)) == 1
          assert Once.run(once, :a, call.(2)) == 1
          assert Once.run(once, :b, call.(3)) == 3
          :done
        end)

      assert result == :done
      assert_received 1
      refute_received 2
      assert_received 3
    end

    assert Once.run(nil, :a, call.(4)) == 4
    assert Once.run(nil, :a, call.(5)) == 5
  end
end
