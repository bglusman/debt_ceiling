defmodule Mix.Tasks.DebtCeiling do
  @shortdoc "Checks the configured debt rules and updates baselines"

  @moduledoc """
  Runs every rule in `.debt_ceiling.exs`, prints the report and exits 1 on a failure.

      mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]

  Without `--check` (the local run) a ceiling rule's baseline is rewritten when its rows differ from the
  counts and its total did not rise; each file written is printed as
  `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`

  Switches:

    * `--check` - CI mode: writes nothing, and fails when a committed total is above the counted total.
    * `--base REF` - compare with the base side of git ref `REF`.
    * `--rule NAME` - run only this rule; may be given more than once.
    * `--today YYYY-MM-DD` - the date the run treats as today (default: today, UTC).

  Exit status: 0, or 1 when a rule fails or on a usage error.
  """

  use Mix.Task

  alias DebtCeiling.{Format, Report, Runner}

  @switches [check: :boolean, base: :string, rule: [:string, :keep], today: :string]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("loadpaths")
    {opts, []} = parse!(args, @switches)

    run_opts = [
      mode: if(opts[:check], do: :check, else: :local),
      base: opts[:base],
      rules: rules(opts),
      today: today!(opts)
    ]

    report = run_report!(run_opts)
    Mix.shell().info(IO.iodata_to_binary(Format.Terminal.render(report)))
    print_written(report)
    finish(report)
  end

  # The helpers below are shared by the task modules in this package.

  @doc false
  def parse!(args, switches) do
    case parse_with_args!(args, switches) do
      {opts, []} ->
        {opts, []}

      {_opts, [arg | _]} ->
        fail!("unexpected argument #{inspect(arg)}; #{valid_switches(switches)}")
    end
  end

  @doc false
  def parse_with_args!(args, switches) do
    case OptionParser.parse(args, strict: switches) do
      {opts, positional, []} ->
        {opts, positional}

      {_opts, _args, invalid} ->
        names = Enum.map_join(invalid, ", ", fn {name, _} -> name end)
        fail!("invalid switch #{names}; #{valid_switches(switches)}")
    end
  end

  defp valid_switches(switches),
    do: "valid switches: " <> Enum.map_join(Keyword.keys(switches), ", ", &switch_name/1)

  @doc false
  def rules(opts) do
    case Keyword.get_values(opts, :rule) do
      [] -> nil
      names -> Enum.map(names, &String.to_atom/1)
    end
  end

  @doc false
  def today!(opts) do
    case opts[:today] do
      nil ->
        nil

      text ->
        case Date.from_iso8601(text) do
          {:ok, date} -> date
          {:error, _} -> fail!("--today must be a date like 2026-01-31, got: #{inspect(text)}")
        end
    end
  end

  @doc false
  def run_report!(run_opts) do
    case Runner.run(File.cwd!(), run_opts) do
      {:ok, %Report{} = report} -> report
      {:error, message} -> fail!(message)
    end
  end

  @doc false
  def print_written(%Report{written: written}) do
    for {rule, old, new} <- written do
      Mix.shell().info(
        "Updated .debt_ceiling/#{rule}.txt (#{old || "none"} -> #{new}). Commit this change."
      )
    end

    :ok
  end

  @doc false
  def finish(%Report{} = report) do
    case Report.exit_status(report) do
      0 -> :ok
      1 -> exit({:shutdown, 1})
    end
  end

  @doc false
  @spec fail!(String.t()) :: no_return()
  def fail!(message) do
    Mix.shell().error(message)
    exit({:shutdown, 1})
  end

  defp switch_name(name), do: "--" <> String.replace(to_string(name), "_", "-")
end
