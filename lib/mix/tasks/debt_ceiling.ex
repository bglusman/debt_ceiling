defmodule Mix.Tasks.DebtCeiling do
  @shortdoc "Checks the configured debt rules and updates baselines"

  @moduledoc """
  Runs every rule in `.debt_ceiling.exs`, prints the report and exits 1 on a failure.

      mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]

  Without `--check` (the local run) a ceiling rule's baseline is rewritten (or a missing one written)
  when its rows differ from the counts and nothing rose: not the total, not a group, against the committed
  baseline or, with `--base`, the base side, and the rule could be counted. A run that wrote nothing for a
  rise says so; `mix debt_ceiling.update` writes it. Each file written is printed as
  `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`

  Switches:

    * `--check` - CI mode: writes nothing, and fails for a rule that rose (a hard rule's rise, against the
      committed baseline or the base side), for a committed file that is not the count (a total above the
      count, rows that differ at the same total, or for a `tier: :reviewed` rule a rise over the file) and
      for a ceiling rule with no committed baseline.
    * `--base REF` - compare with the base side of git ref `REF`. The report then also lists the new,
      removed and changed rules, and every rule with an `allow_rise:` that still has room, with what is
      left.
    * `--rule NAME` - run only this rule; may be given more than once.
    * `--today YYYY-MM-DD` - the date the run treats as today (default: today, UTC). A later one shows
      which debt tags will be overdue by then. It is for the report only: the lines on overdue calls that a
      compile prints, also the one this task runs, go by today's date.

  The report starts with the debt tags whose `until:` date has passed and that still have calls. One with
  `on_due: :fail` (its own, or the config's `deadlines:`) fails the run; the baselines are written as they
  would be without it.

  The project is compiled first when a rule's source is a module of its own, and when a rule on
  `:debt_tags` runs. If it does not compile, the task stops with exit status 1 and writes nothing.

  Exit status: 0, or 1 when a rule fails or on a usage error.
  """

  use Mix.Task

  alias DebtCeiling.CLI

  @switches [check: :boolean, base: :string, rule: [:string, :keep], today: :string]

  @impl Mix.Task
  def run(args) do
    CLI.prepare_project()
    {opts, []} = CLI.parse!(args, @switches)

    rule_opts = CLI.rule_opts(opts)
    mode = if opts[:check], do: :check, else: :local

    report =
      CLI.run_report!([mode: mode, base: opts[:base], today: CLI.today!(opts)] ++ rule_opts)

    CLI.print_report(report)
    CLI.print_written(report)
    CLI.finish(report)
  end
end
