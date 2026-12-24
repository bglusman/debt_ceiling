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

  describe "files read and parsed" do
    # `fun` for `Once.file/5`: counts its calls, and stands for `size` bytes of source.
    defp read(once, root, file, size \\ 10) do
      Once.file(once, root, file, {:read, root, file}, fn ->
        send(self(), {:read, root, file})
        {:result, size}
      end)
    end

    defp reads,
      do: Stream.repeatedly(fn -> receive_read() end) |> Enum.take_while(& &1) |> length()

    defp receive_read do
      receive do
        {:read, _, _} -> true
      after
        0 -> false
      end
    end

    test "a file is kept for the rule that comes after, and let go of when the last one is done" do
      Once.scope(fn once ->
        Once.plan(once, "/a", :first, ["x"])
        Once.plan(once, "/a", :second, ["x"])

        assert Once.begin(once, "/a", :first) == ["x"]
        assert read(once, "/a", "x") == :result
        assert read(once, "/a", "x") == :result
        assert reads() == 1
        Once.finish(once, "/a", ["x"])
        # A rule is still to come.
        assert read(once, "/a", "x") == :result
        assert reads() == 0

        assert Once.begin(once, "/a", :second) == ["x"]
        assert read(once, "/a", "x") == :result
        assert reads() == 0
        Once.finish(once, "/a", ["x"])

        assert read(once, "/a", "x") == :result
        assert reads() == 1
      end)
    end

    test "a rule that runs alone, or the last to ask, keeps nothing" do
      Once.scope(fn once ->
        Once.plan(once, "/a", :only, ["x"])
        Once.begin(once, "/a", :only)
        read(once, "/a", "x")
        read(once, "/a", "x")
        assert reads() == 2
        assert [] = :ets.match_object(once, {{:read, :_, :_}, :_, :_})
      end)
    end

    test "a file no rule planned is not kept, nor is one of another root" do
      Once.scope(fn once ->
        Once.plan(once, "/a", :later, ["x"])
        read(once, "/a", "y")
        read(once, "/a", "y")
        read(once, "/b", "x")
        read(once, "/b", "x")
        assert reads() == 4
      end)
    end

    test "no more than a fixed amount of source is kept; the budget comes back with the files" do
      Once.scope(fn once ->
        Once.plan(once, "/a", :later, ["big", "also", "small"])

        # 25 MB of source is kept; another 25 MB would pass the limit, so it is read again; a small
        # file still fits.
        read(once, "/a", "big", 25_000_000)
        read(once, "/a", "also", 25_000_000)
        read(once, "/a", "small", 1_000)
        assert reads() == 3
        read(once, "/a", "big", 25_000_000)
        read(once, "/a", "also", 25_000_000)
        read(once, "/a", "small", 1_000)
        assert reads() == 1

        # What goes, gives its share back.
        Once.begin(once, "/a", :later)
        Once.finish(once, "/a", ["big", "also", "small"])
        assert :ets.lookup(once, :kept) == [{:kept, 0}]
      end)
    end

    test "a run without a table reads each time" do
      assert read(nil, "/a", "x") == :result
      assert read(nil, "/a", "x") == :result
      assert reads() == 2
      assert Once.plan(nil, "/a", :r, ["x"]) == :ok
      assert Once.begin(nil, "/a", :r) == []
      assert Once.finish(nil, "/a", ["x"]) == :ok
    end
  end

  test "drops what a root's work left, and nothing else" do
    Once.scope(fn once ->
      Once.run(once, {:listing, "/a", "lib"}, fn -> 1 end)

      for root <- ["/a", "/b"] do
        Once.plan(once, root, :later, ["x"])
        Once.file(once, root, "x", {:read, root, "x"}, fn -> {1, 5} end)
        Once.file(once, root, "x", {:parse, root, "x", []}, fn -> {1, 5} end)
      end

      Once.run(once, :other, fn -> 3 end)
      assert Once.drop_root(once, "/a") == :ok

      assert Once.run(once, {:listing, "/a", "lib"}, fn -> :again end) == :again
      assert Once.file(once, "/a", "x", {:read, "/a", "x"}, fn -> {:again, 5} end) == :again
      assert Once.file(once, "/b", "x", {:read, "/b", "x"}, fn -> {:again, 5} end) == 1
      assert Once.file(once, "/b", "x", {:parse, "/b", "x", []}, fn -> {:again, 5} end) == 1
      assert Once.run(once, :other, fn -> :again end) == 3
      assert :ets.lookup(once, :kept) == [{:kept, 10}]
    end)

    assert Once.drop_root(nil, "/a") == :ok
  end
end
