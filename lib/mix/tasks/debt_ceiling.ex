defmodule Mix.Tasks.DebtCeiling do
  @shortdoc "Checks the configured debt rules and updates baselines"

  @moduledoc """
  Runs every rule in `.debt_ceiling.exs`, prints the report and exits 1 on a failure.

      mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]

  Without `--check` (the local run) a ceiling rule's baseline is rewritten when its rows differ from the
  counts and its total did not rise; each file written is printed as
  `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`

  Switches:

    * `--check` - CI mode: writes nothing, and fails when a committed total is above the counted total
      or a ceiling rule has no committed baseline.
    * `--base REF` - compare with the base side of git ref `REF`.
    * `--rule NAME` - run only this rule; may be given more than once.
    * `--today YYYY-MM-DD` - the date the run treats as today (default: today, UTC).

  Exit status: 0, or 1 when a rule fails or on a usage error.
  """

  use Mix.Task

  alias DebtCeiling.CLI

  @switches [check: :boolean, base: :string, rule: [:string, :keep], today: :string]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("loadpaths")
    {opts, []} = CLI.parse!(args, @switches)

    run_opts = [
      mode: if(opts[:check], do: :check, else: :local),
      base: opts[:base],
      rules: CLI.rules(opts),
      today: CLI.today!(opts)
    ]

    report = CLI.run_report!(run_opts)
    CLI.print_report(report)
    CLI.print_written(report)
    CLI.finish(report)
  end
end
