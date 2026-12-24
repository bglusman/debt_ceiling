defmodule Mix.Tasks.DebtCeiling.Report do
  @shortdoc "Prints or writes the debt report without touching baselines"

  @moduledoc """
  Renders the report for the current checkout. It judges as `mix debt_ceiling --check` does (a rise, a
  committed file that is not the count, or a missing baseline, is a failure in it), writes nothing under
  `.debt_ceiling/`, and exits 0 whatever the outcomes (use `mix debt_ceiling --check` to gate).

      mix debt_ceiling.report [--format terminal|json] [--base REF] [--rule NAME]... [--today YYYY-MM-DD] [--out PATH]

  Switches:

    * `--format` - `terminal` (default) or `json`.
    * `--base REF` - compare with the base side of git ref `REF`.
    * `--rule NAME` - report only this rule; may be given more than once.
    * `--today YYYY-MM-DD` - the date the report takes for today (default: today, UTC). A later one shows
      which debt tags will be overdue by then, without a run that writes baselines.
    * `--out PATH` - write the report to this file (relative to the project root) instead of printing
      it. Required for `json`, so that compiler output on stdout cannot corrupt it.

  The project is compiled first when a rule's source is a module of its own, and when a rule on
  `:debt_tags` runs. If it does not compile, the task stops with exit status 1 and writes nothing.
  """

  use Mix.Task

  alias DebtCeiling.{CLI, Format}

  @impl Mix.Task
  def run(args) do
    CLI.prepare_project()

    {opts, []} =
      CLI.parse!(args,
        format: :string,
        base: :string,
        rule: [:string, :keep],
        today: :string,
        out: :string
      )

    format = format!(opts)

    if format == "json" and is_nil(opts[:out]),
      do: CLI.fail!("--format json needs --out PATH")

    report =
      CLI.run_report!(
        [mode: :check, base: opts[:base], today: CLI.today!(opts)] ++ CLI.rule_opts(opts)
      )

    case opts[:out] do
      nil -> CLI.print_report(report)
      out -> write!(out, render(format, report))
    end
  end

  defp format!(opts) do
    case Keyword.get(opts, :format, "terminal") do
      format when format in ["terminal", "json"] -> format
      other -> CLI.fail!("--format must be terminal or json, got: #{inspect(other)}")
    end
  end

  defp render("json", report), do: Format.JSON.render(report) <> "\n"

  defp render("terminal", report),
    do: IO.iodata_to_binary(Format.Terminal.render(report, ansi: false))

  defp write!(out, content) do
    path = Path.expand(out)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content) do
      Mix.shell().info("Wrote #{out}")
    else
      {:error, reason} ->
        CLI.fail!("could not write #{out}: #{:file.format_error(reason)}")
    end
  end
end
