defmodule Mix.Tasks.Compile.DebtCeilingCallbacksTest do
  # What the tracer leaves in Mix when a project's compile is run again and again, as a code reloader does
  # (`compile.elixir` run directly, never `compile`).
  use DebtCeiling.Test.CompilerCase, async: true

  alias DebtCeiling.Calls

  # Runs `code` in the project, in a `mix run` that has compiled it already.
  defp run_in(dir, code) do
    {output, status} = mix(dir, ["run", "--no-start", "-e", code])
    assert status == 0, output
    output
  end

  @reload """
  reload = fn file, text ->
    File.write!(file, text)
    Mix.Task.reenable("compile.elixir")
    Mix.Task.run("compile.elixir", [])
  end
  """

  test "repeated compile.elixir leaves no callbacks behind", %{tmp_dir: dir} do
    shop(dir)

    output =
      run_in(dir, """
      #{@reload}
      count = fn ->
        {[frame | _], _} = :sys.get_state(Mix.ProjectStack)
        length(frame.after_compiler[:elixir] || [])
      end
      for n <- 1..5, do: reload.("lib/orders.ex", "defmodule Shop.Orders do\\n  def n, do: 1\\nend\\n" <> String.duplicate("\\n", n))
      IO.puts("callbacks: \#{count.()}")
      """)

    assert output =~ "callbacks: 0"
  end

  test "a whole compile has one callback, however many files it compiles", %{tmp_dir: dir} do
    files = for n <- 1..40, into: %{}, do: {"lib/m#{n}.ex", "defmodule Shop.M#{n} do\nend\n"}
    shop(dir, files)

    # A tracer after the package's reports how many callbacks Mix holds whenever a file is done.
    probe = """
    defmodule Probe do
      def trace(:stop, _env) do
        {[frame | _], _} = :sys.get_state(Mix.ProjectStack)
        n = length(frame.after_compiler[:elixir] || [])
        File.write!(Path.join(#{inspect(dir)}, "callbacks.log"), "\#{n}\n", [:append])
        :ok
      end

      def trace(_event, _env), do: :ok
    end

    """

    write(dir, %{
      "mix.exs" =>
        probe <>
          String.replace(
            mix_exs(:shop),
            "tracers: [DebtCeiling.Tracer",
            "tracers: [DebtCeiling.Tracer, Probe"
          )
    })

    {_output, 0} = mix(dir, ["compile", "--force"])

    counts =
      dir
      |> Path.join("callbacks.log")
      |> File.read!()
      |> String.split()
      |> Enum.map(&String.to_integer/1)

    assert length(counts) >= 40
    assert Enum.max(counts) == 1
  end

  test "a compile that fails after direct ones keeps the records those made", %{tmp_dir: dir} do
    shop(dir)
    assert {0, _, _} = compile(dir)

    run_in(dir, """
    #{@reload}
    reload.("lib/orders.ex", "defmodule Shop.Orders do\\n  def total(x), do: Shop.Pricing.compute(x, 3)\\nend\\n")
    File.write!("lib/broken.ex", "defmodule Shop.Broken do\\n  def a(, do: 1\\nend\\n")
    Mix.Task.reenable("compile.all")
    Mix.Task.reenable("compile.elixir")
    Mix.Task.reenable("compile")
    try do
      Mix.Task.run("compile", ["--no-warnings-as-errors", "--return-errors"])
    catch
      :exit, _ -> :failed
    end
    """)

    recorded =
      Path.join(dir, "_build/dev/debt_ceiling/calls")
      |> Calls.read_all()
      |> Map.keys()

    assert "lib/orders.ex" in recorded
  end
end
