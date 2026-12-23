defmodule DebtCeiling.Build do
  @moduledoc false
  # Compiles the current Mix project for a run.
  #
  # Warnings are not errors here, so that a strict tag does not stop `mix debt_ceiling.update` from
  # recording an agreed rise.
  #
  # `--return-errors` is not used: what the task returns may be the result of another one (the last step
  # of an alias, an umbrella's protocol consolidation), but a compile that fails always exits.

  alias Mix.Tasks.DebtCeiling.EachApp

  @typedoc "`DebtCeiling.Runner` fails a rule with this error whatever its tier."
  @type failure :: {:error, {:not_compiled, String.t()}}

  @doc false
  # As `mix compile`, which Mix runs once in a VM.
  @spec compile() :: :ok | failure()
  def compile, do: run([])

  @doc false
  # Compiles every file again, also when the project was compiled in this VM.
  @spec force() :: :ok | failure()
  def force do
    enable()
    run(["--force"])
  end

  defp run(args) do
    _ = Mix.Task.run("compile", args ++ ["--no-warnings-as-errors", "--debt-quiet"])
    :ok
  catch
    # Mix has printed the errors. The compilers are enabled for a later run in this VM, which would
    # otherwise take the project for compiled.
    :exit, {:shutdown, _status} ->
      enable()

      failed(
        "the project does not compile (see the errors above), so its calls cannot be counted"
      )

    kind, reason ->
      enable()
      banner = Exception.format_banner(kind, reason, __STACKTRACE__)
      failed("compiling the project failed, so its calls cannot be counted: #{banner}")
  end

  defp failed(message), do: {:error, {:not_compiled, message}}

  # Mix runs a task once: each compiler must be enabled again, or nothing would compile.
  defp enable do
    compilers = EachApp.map(fn -> Mix.Project.config()[:compilers] || Mix.compilers() end)

    ["compile", "compile.all", "compile.protocols"]
    |> Enum.concat(for name <- Enum.concat(compilers), uniq: true, do: "compile.#{name}")
    |> Enum.each(&Mix.Task.reenable/1)
  end
end
