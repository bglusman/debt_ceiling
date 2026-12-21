defmodule Mix.Tasks.DebtCeiling.Update do
  @shortdoc "Rewrites debt baselines to the current counts, rises included"

  @moduledoc """
  Rewrites ceiling baselines to the current counts, including a rise (for a reviewed rule, or a hard
  one the owner has agreed to raise). Replaces a baseline that holds merge conflict markers.

      mix debt_ceiling.update [--rule NAME]...

  Switches:

    * `--rule NAME` - update only this rule; may be given more than once.

  Prints each file written as `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`
  Exit status: 0, or 1 on a failure or a usage error.
  """

  use Mix.Task

  alias Mix.Tasks.DebtCeiling, as: Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("loadpaths")
    {opts, []} = Task.parse!(args, rule: [:string, :keep])

    report = Task.run_report!(mode: :update, rules: Task.rules(opts))
    Task.print_written(report)
    Task.finish(report)
  end
end
