defmodule Mix.Tasks.DebtCeiling.Update do
  @shortdoc "Rewrites debt baselines to the current counts, rises included"

  @moduledoc """
  Rewrites ceiling baselines to the current counts, including a rise. Replaces a baseline that holds merge
  conflict markers. Ledger and signal rules have no baseline file.

  A rise is for a rule with `tier: :reviewed`, where CI lists it for the reviewer. `mix debt_ceiling --check
  --base REF` in CI still refuses a rise of a `:hard` rule, whatever the committed file says: it compares the
  count with the base branch's. To land a rise that was agreed, give the rule an `allow_rise:` in the same
  pull request, which lets a rise of the total up to `to` through as a review and leaves the rule hard:

      config_reads: [pattern: ..., allow_rise: [to: 24, reason: "tenant migration, paid back in January"]]

  For a rule with `group_by:` (every debt tag rule) the groups' rises over their base totals must also fit
  in what the total may still rise, so a call moved from one group to another is not excused. The room up
  to `to` is open to every pull request until the line is deleted, and every `--base` run lists the rule
  with what is left. Delete it in the next pull request. For one line of code, the rule's `exempt_marker:`
  takes it out of the count without a rise.

      mix debt_ceiling.update [--rule NAME]... [--base REF]

  Switches:

    * `--rule NAME` - update only this rule; may be given more than once.
    * `--base REF` - compare with the base side of git ref `REF`; a rise the update wrote is reported
      (and fails a hard rule, as CI will).

  Prints each file written as `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`
  The project is compiled first when a rule's source is a module of its own, and when a rule on
  `:debt_tags` runs. If it does not compile, the task stops with exit status 1 and writes nothing.

  An overdue debt tag does not fail an update, with `on_due: :fail` neither: the report still starts with
  it, and marks its rule `REVIEW`, as `mix debt_ceiling` will fail for it.

  Exit status: 0, or 1 on a failure or a usage error.
  """

  use Mix.Task

  alias DebtCeiling.CLI

  @impl Mix.Task
  def run(args) do
    CLI.prepare_project()
    {opts, []} = CLI.parse!(args, rule: [:string, :keep], base: :string)

    report = CLI.run_report!([mode: :update, base: opts[:base]] ++ CLI.rule_opts(opts))
    CLI.print_report(report)
    CLI.print_written(report)
    CLI.finish(report)
  end
end
