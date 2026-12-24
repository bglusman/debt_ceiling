defmodule DebtCeiling.Sources.PatternManyTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Context, Rule}
  alias DebtCeiling.Sources.Pattern

  setup {DebtCeiling.Test.TmpDir, :unique}

  defp findings(dir, source, opts) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), source)
    rule = Rule.new(name: :reads, source: Pattern, policy: :ceiling, tier: :hard, opts: opts)

    ctx = %Context{
      root: dir,
      config: %Config{root: dir},
      rule: rule,
      cache_dir: Path.join(dir, "_build/debt_ceiling"),
      today: ~D[2026-12-23],
      files: ["lib/a.ex"]
    }

    Pattern.findings(ctx, opts)
  end

  defp lines(dir, source, opts) do
    assert {:ok, found} = findings(dir, source, opts)
    Enum.map(found, & &1.line)
  end

  @clock """
  defmodule Shop do
    def a, do: DateTime.utc_now()
    def b, do: System.os_time()
    def c, do: Process.sleep(1)
    def d, do: NaiveDateTime.utc_now()
  end
  """

  describe "pattern: a list" do
    test "counts what any of the patterns matches", %{tmp_dir: dir} do
      pattern = [{:call, DateTime, :utc_now}, {:call, System, :os_time}]
      assert lines(dir, @clock, pattern: pattern) == [2, 3]
    end

    test "a node that two patterns match is one finding", %{tmp_dir: dir} do
      pattern = [
        {:call, DateTime, :utc_now},
        {:match, quote(do: DateTime.utc_now())},
        {:call, DateTime, :any},
        {:call, System, :os_time}
      ]

      assert lines(dir, @clock, pattern: pattern) == [2, 3]
    end

    test "a list of one is the pattern itself", %{tmp_dir: dir} do
      assert {:ok, [one]} = findings(dir, @clock, pattern: [{:call, DateTime, :utc_now}])
      assert {:ok, [same]} = findings(dir, @clock, pattern: {:call, DateTime, :utc_now})
      assert one == same
    end

    test "a call and a module reference on the same line are two nodes", %{tmp_dir: dir} do
      pattern = [{:call, DateTime, :utc_now}, {:module, DateTime}]
      assert lines(dir, @clock, pattern: pattern) == [2, 2]
    end

    test "the message names the pattern that matched, or those that did", %{tmp_dir: dir} do
      pattern = [
        {:call, DateTime, :utc_now},
        {:call, System, :os_time},
        {:match, quote(do: System.os_time())}
      ]

      assert {:ok, [a, b]} = findings(dir, @clock, pattern: pattern)
      assert a.message == "call to DateTime.utc_now"
      assert b.message == "call to System.os_time and match of System.os_time()"
    end

    test "message: replaces them all", %{tmp_dir: dir} do
      pattern = [{:call, DateTime, :utc_now}, {:call, System, :os_time}]
      assert {:ok, found} = findings(dir, @clock, pattern: pattern, message: "Use Clock.")
      assert Enum.map(found, & &1.message) == ["Use Clock.", "Use Clock."]
    end

    test "a pattern list keeps what each kind of pattern counts", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        @spec a() :: DateTime.t()
        def a, do: %DateTime{}
        def b, do: apply(:"Elixir.System", :os_time, [])
        def c, do: &DateTime.utc_now/0
        def d, do: :k |> DateTime.utc_now()
      end
      """

      assert lines(dir, source, pattern: {:module, DateTime}) == [2, 3, 5, 6]
      assert lines(dir, source, pattern: {:call, DateTime, :any}) == [5, 6]

      assert lines(dir, source, pattern: [{:module, DateTime}, {:call, DateTime, :any}]) ==
               [2, 3, 5, 5, 6, 6]

      # The apply/3 is a call of System.os_time/0, too.
      assert lines(dir, source, pattern: [{:struct, DateTime}, {:call, System, :os_time}]) == [
               3,
               4
             ]

      assert lines(dir, source, pattern: [{:module, System}, {:struct, DateTime}]) == [3, 4]
    end

    test "explain/1 lists every pattern" do
      text =
        Pattern.explain(pattern: [{:call, DateTime, :utc_now}, {:module, System}])

      assert text =~ "call to DateTime.utc_now"
      assert text =~ "reference to System"
    end

    test "validate_opts/1 wants a non-empty list of valid patterns" do
      ok = [{:call, DateTime, :utc_now}, {:module, System}]
      assert Pattern.validate_opts(pattern: ok) == {:ok, [pattern: ok]}

      for bad <- [[], [{:call, DateTime, :utc_now}, {:bogus, 1}], [[{:module, System}]], [1]] do
        assert {:error, msg} = Pattern.validate_opts(pattern: bad)
        assert msg =~ "pattern"
      end

      assert {:error, msg} = Pattern.validate_opts(pattern: [])
      assert msg =~ "not be empty"
    end
  end

  describe "except:" do
    @own_key """
    defmodule Shop.Tenant do
      def own, do: Application.get_env(:shop, __MODULE__)
      def other, do: Application.get_env(:shop, :other)
      def piped, do: :shop |> Application.get_env(__MODULE__)
    end
    """

    test "a node that the excepted pattern matches is not counted", %{tmp_dir: dir} do
      opts = [
        pattern: {:call, Application, [:get_env, :fetch_env]},
        except: {:match, quote(do: Application.get_env(_, __MODULE__))}
      ]

      assert lines(dir, @own_key, opts) == [3]
    end

    test "a list of excepted patterns", %{tmp_dir: dir} do
      opts = [
        pattern: {:call, Application, :get_env},
        except: [
          {:match, quote(do: Application.get_env(_, __MODULE__))},
          {:match, quote(do: Application.get_env(_, :other))}
        ]
      ]

      assert lines(dir, @own_key, opts) == []
    end

    test "everything inside an excepted node is excepted", %{tmp_dir: dir} do
      source = """
      defmodule Shop.Csv do
        use Boundary, deps: [NimbleCSV, Shop.Money]
        def parse(s), do: NimbleCSV.parse_string(s)
      end
      """

      opts = [pattern: {:module, NimbleCSV}, except: {:match, quote(do: use(Boundary, ...))}]
      assert lines(dir, source, opts) == [3]

      # Without the exception both lines count.
      assert lines(dir, source, pattern: {:module, NimbleCSV}) == [2, 3]
    end

    test "a node that encloses an excepted one is still counted", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: Repo.transaction(fn -> Repo.all(Q) end)
        def b, do: Repo.all(Q)
      end
      """

      opts = [
        pattern: [{:call, Repo, :transaction}, {:call, Repo, :all}],
        except: {:call, Repo, :all}
      ]

      assert lines(dir, source, opts) == [2]
    end

    test "an excepted node takes its whole subtree, whatever pattern counted what is inside",
         %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        def a, do: Repo.transaction(fn -> Repo.all(Q) end)
        def b, do: Repo.all(Q)
      end
      """

      opts = [pattern: {:call, Repo, :all}, except: {:call, Repo, :transaction}]
      assert lines(dir, source, opts) == [3]
    end

    test "exempt_marker and allowed_in still apply", %{tmp_dir: dir} do
      source = """
      defmodule Shop.Tenant do
        def a, do: Application.get_env(:shop, :a) # seam: ok
        def b, do: Application.get_env(:shop, :b)
        def c, do: Application.get_env(:shop, __MODULE__)
      end
      """

      opts = [
        pattern: {:call, Application, :get_env},
        except: {:match, quote(do: Application.get_env(_, __MODULE__))},
        exempt_marker: "# seam:"
      ]

      assert lines(dir, source, opts) == [3]
      assert lines(dir, source, opts ++ [allowed_in: ["lib/a.ex"]]) == []
    end

    test "typespecs and pipes read as they do for the counted patterns", %{tmp_dir: dir} do
      source = """
      defmodule Shop do
        @spec a() :: String.t()
        def a, do: :x |> Enum.map(& &1)
        def b, do: Enum.map([], & &1)
      end
      """

      opts = [pattern: {:call, Enum, :map}, except: {:match, quote(do: _ |> Enum.map(_))}]
      assert lines(dir, source, opts) == []

      opts = [pattern: {:call, String, :t}]
      assert lines(dir, source, opts) == []
    end

    test "explain/1 says what is excepted" do
      text =
        Pattern.explain(
          pattern: {:call, Application, :get_env},
          except: [{:module, Shop}, {:match, quote(do: use(Boundary, ...))}]
        )

      assert text =~ "reference to Shop"
      assert text =~ "use Boundary, ..."
      assert text =~ "inside"
    end

    test "validate_opts/1 wants a valid pattern or a non-empty list of them" do
      base = [pattern: {:call, Application, :get_env}]
      ok = {:module, Shop}
      assert Pattern.validate_opts(base ++ [except: ok]) == {:ok, base ++ [except: ok]}
      assert Pattern.validate_opts(base ++ [except: [ok]]) == {:ok, base ++ [except: [ok]]}

      for bad <- [[], {:bogus, 1}, [ok, 2], "x"] do
        assert {:error, msg} = Pattern.validate_opts(base ++ [except: bad])
        assert msg =~ "except"
      end
    end

    test "option_keys/0 names pattern, except, allowed_in and exempt_marker" do
      assert Pattern.option_keys() == [:pattern, :except, :allowed_in, :exempt_marker]
    end
  end

  describe "many files" do
    defp many(dir, count, bad \\ %{}) do
      File.mkdir_p!(Path.join(dir, "lib"))

      for n <- 1..count do
        path = Path.join(dir, "lib/f#{String.pad_leading("#{n}", 3, "0")}.ex")

        File.write!(
          path,
          Map.get(bad, n, "defmodule F#{n} do\n  def a, do: Process.put(:k, #{n})\nend\n")
        )

        "lib/f#{String.pad_leading("#{n}", 3, "0")}.ex"
      end
    end

    defp run_files(dir, files, opts) do
      rule = Rule.new(name: :many, source: Pattern, policy: :ceiling, tier: :hard, opts: opts)

      ctx = %Context{
        root: dir,
        config: %Config{root: dir},
        rule: rule,
        cache_dir: Path.join(dir, "_build/debt_ceiling"),
        today: ~D[2026-12-23],
        files: files
      }

      Pattern.findings(ctx, opts)
    end

    test "findings come in the order of the files, however they were worked on", %{tmp_dir: dir} do
      files = many(dir, 100)
      assert {:ok, found} = run_files(dir, files, pattern: {:call, Process, :put})
      assert Enum.map(found, & &1.file) == files
      assert Enum.all?(found, &(&1.line == 2))
    end

    test "the error is that of the first file that has one", %{tmp_dir: dir} do
      bad = %{70 => "defmodule (", 20 => "x = (1 +\n", 90 => <<255>>}
      files = many(dir, 100, bad)

      assert {:error, "lib/f020.ex:" <> _} =
               run_files(dir, files, pattern: {:call, Process, :put})
    end

    test "an unreadable file in many is an error naming it", %{tmp_dir: dir} do
      files = many(dir, 60)
      File.rm!(Path.join(dir, "lib/f050.ex"))
      assert {:error, message} = run_files(dir, files, pattern: {:call, Process, :put})
      assert message =~ "lib/f050.ex: cannot be read"
    end
  end
end
