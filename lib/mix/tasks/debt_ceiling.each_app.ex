defmodule Mix.Tasks.DebtCeiling.EachApp do
  @moduledoc false
  # Not for the command line: `run/1` with a function calls it in the current project or, from an
  # umbrella's root, in each app, as Mix enters it to compile it. Mix has no other public way to do that
  # than a recursive task. `map/1` is the way to call it.

  use Mix.Task

  @recursive true

  @doc false
  # What `fun` returns in each app, dependencies first; in a project that is no umbrella, a list of one.
  @spec map((-> result)) :: [result] when result: term()
  def map(fun) do
    # With MIX_DEBUG=1, Mix prints a task's arguments, which a function is not fit for.
    debug? = Mix.debug?()
    Mix.debug(false)

    try do
      result = Mix.Task.run("debt_ceiling.each_app", [fun])
      if Mix.Project.umbrella?(), do: result, else: [result]
    after
      Mix.debug(debug?)
    end
  end

  @impl true
  def run([fun]) when is_function(fun, 0) do
    # Mix runs a task once in each project.
    Mix.Task.reenable("debt_ceiling.each_app")
    fun.()
  end

  def run(_args),
    do: DebtCeiling.CLI.fail!("mix debt_ceiling.each_app is internal to debt_ceiling")
end
