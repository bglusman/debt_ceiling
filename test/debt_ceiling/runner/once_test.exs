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

  test "drops what a root's work left, and nothing else" do
    Once.scope(fn once ->
      for key <- [{:read, "/a", "x"}, {:parse, "/a", "x", []}, {:listing, "/a", "lib"}] do
        Once.run(once, key, fn -> 1 end)
      end

      Once.run(once, {:read, "/b", "x"}, fn -> 2 end)
      Once.run(once, :other, fn -> 3 end)
      assert Once.drop_root(once, "/a") == :ok

      assert Once.run(once, {:read, "/a", "x"}, fn -> :again end) == :again
      assert Once.run(once, {:parse, "/a", "x", []}, fn -> :again end) == :again
      assert Once.run(once, {:listing, "/a", "lib"}, fn -> :again end) == :again
      assert Once.run(once, {:read, "/b", "x"}, fn -> :again end) == 2
      assert Once.run(once, :other, fn -> :again end) == 3
    end)

    assert Once.drop_root(nil, "/a") == :ok
  end
end
