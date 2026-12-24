defmodule Mix.Tasks.Compile.DebtCeiling do
  @shortdoc "Warns about new calls of code tagged as debt"

  @moduledoc """
  A compiler that warns when code starts to call a function or module tagged as debt
  (see `DebtCeiling.Tags`).

  It runs after the Elixir compiler and reads the calls that `DebtCeiling.Tracer` recorded, so a project
  needs both, in the environments the dependency is installed in:

      compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
      elixirc_options: [
        tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])
      ]

  `mix igniter.install debt_ceiling` adds them. In an umbrella, both go in each app's `mix.exs`, and so does
  the dependency: Mix compiles an app with only its own dependencies loaded. Without a
  `.debt_ceiling.exs` at the project root (the umbrella's in an umbrella) it does nothing.

  ## What it prints

  A call that is not in the debt rule's baseline (`.debt_ceiling/debt_calls.txt`, or the file of the
  rule whose source is `:debt_tags`), on every compile until it goes away or the baseline has it:

      debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
        Use MyApp.Pricing.quote/2. This raises its ceiling 14 -> 15; CI refuses the rise.

  When as many calls went away elsewhere (a function was renamed, say), it says that the ceiling holds
  instead. A tag that has no ceiling yet gets one message with the number of its call sites. The calls
  the baseline has get one line, for the files just compiled:

      debt: 12 known call sites of tagged code in files just compiled

  A call of a tag whose `until:` date has passed, the baseline's calls too, in the files just compiled (all
  of them are in the report of `mix debt_ceiling`):

      debt: MyApp.Orders.total/1 calls MyApp.Pricing.compute/2, overdue since 2027-06-30 (12 days): pricing v1.

  When more than one function of a file calls it, they share a line:

      debt: 10 calls of MyApp.Pricing.compute/2 in lib/orders.ex, overdue since 2027-06-30 (12 days): pricing v1.

  After ten such lines there is only the number of the calls left. Editors get a diagnostic for each call.
  Today is the date in UTC, and the day of the deadline itself is not overdue. A dependency's own tags are
  never overdue.

  A counted file that no app compiles in this environment (`test/support` in `:dev`, say) counts with its
  rows in the baseline, and the message says how many of the calls are counted so.

  It also reports a tag with unknown keys or bad values, one in `debt_tags:` on a function that its module
  does not have, `@doc debt:` on a private function (Elixir drops the docs of private functions), files
  whose calls were not recorded, and a config or baseline it cannot read.

  The package's own tasks (`mix debt_ceiling` and the others that compile the project) pass the switch
  `--debt-quiet`: their report lists the new calls, the tags without a ceiling and the overdue ones itself, so
  the compile does not say them again, nor an error of the config or of the paths, which the task reports.
  It still prints what is an error, and every other problem.

  ## What fails a compile

  By default nothing does: the messages are warnings, and `mix debt_ceiling --check` decides in CI. When
  warnings are errors (`mix compile --warnings-as-errors`, or `warnings_as_errors: true` in
  `elixirc_options`), a new call that raises the ceiling fails the compile if its tag has `strict: true`,
  or has no `strict:` of its own and `.debt_ceiling.exs` sets `strict: true`. `mix test --warnings-as-errors` does not pass the
  switch to compilers other than Elixir's; set the option in `elixirc_options` for that.

  A missed deadline never fails a compile, whatever `on_due:`, `strict:` and the warning settings are: with
  `on_due: :fail` it is `mix debt_ceiling` that fails. A date must not stop people from compiling code that
  nobody changed.

  The tags of code compiled without docs (`docs: false` in `elixirc_options`) cannot be read; those in the
  config still work. With a rule that counts debt tags, or a baseline of them, each compile says so in one
  line for each such app. It fails nothing for it, even if the tag is strict and warnings are errors.
  In `mix debt_ceiling` it is an error of the `:debt_tags` rule until the docs are back: exit 1 for a `:hard`
  rule (the default), and the baseline stays as it is. A baseline without such a rule is not checked by
  `mix debt_ceiling` at all, so there the line is all you get. A dependency without docs is named only when
  the baseline has a tag of it.

  ## In an umbrella

  The compiler runs for each app right after it is compiled, but a ceiling is one total over all apps. A
  new call is judged when the total is above the ceiling by the calls recorded so far, or when every
  counted file of every app has been compiled. Until then it is undecided: the message names the files
  it waits for, nothing fails, and the first later app that can decide it does. The files of an app
  without this compiler and the tracer are waited for on every compile, so add both to each app.

    * Compile from the umbrella's root to have every new call decided. From an app's directory, Mix
      compiles only that app and its dependencies, and those with `--no-warnings-as-errors`: a new strict
      call in a dependency is reported there, but fails only a compile from the root, or from the
      dependency's own directory.
    * A strict call can fail an app though a later app has just lost as many calls, when that is because
      of a macro and not of an edit to its own files: only compiling the later app shows it, and the
      failure comes first. Run `mix compile --no-warnings-as-errors` once.
    * Declare the apps an app calls (`in_umbrella: true`). One that is not declared may be compiled later,
      so the first compile can miss its tags: the calls of them are found by the next compile. For the
      same reason a tag in such an app is undecided while its file has changed.
    * The doc tags of a package are read for the apps that declare it. A call from another app is counted
      by `mix debt_ceiling` only.
  """

  use Mix.Task.Compiler

  alias DebtCeiling.{Calls, Config}
  alias DebtCeiling.Compiler.{App, Check, Manifest, Message, Messages}

  @recursive true

  # What a run's result has for the manifest.
  @kept [:files, :missing, :undecided, :no_docs]

  @impl Mix.Task.Compiler
  def run(args) do
    app = App.current()

    case load_config(app.root) do
      {:ok, config} ->
        manifest = Manifest.read(app.manifest)
        check(app, config, manifest, args)

      {:error, :not_found} ->
        _ = File.rm(app.manifest)
        {:noop, []}

      # The files stay as they were seen last, so those just compiled count as such next time.
      {:error, message} ->
        problem(app, message, args)
    end
  end

  # A directory of the app that cannot be read is said, not a crash of the compile; its files are not
  # counted, so nothing is judged.
  defp check(app, config, manifest, args) do
    app |> Check.run(config, manifest, warnings_as_errors?(args)) |> finish(app, args)
  rescue
    e in DebtCeiling.Files.Error -> problem(app, e.message, args)
  end

  defp problem(app, message, args) do
    kept = Map.take(Manifest.read(app.manifest), [:files, :missing])

    problem = %{
      messages: [Messages.reported_problem(message)],
      known: 0,
      failed: 0,
      compiled?: false
    }

    kept |> Map.merge(problem) |> finish(app, args)
  end

  # A config may read a file: it is evaluated in the root, as the other tasks do, though Mix compiles an
  # umbrella's app in the app's directory. The current directory is the whole VM's, but nothing else
  # runs between two compilers.
  defp load_config(root) do
    File.cd!(root, fn -> Config.load(root, skip_unavailable_sources: true) end)
  end

  # The switch wins over the option, as for the Elixir compiler. Other switches are not this one's.
  defp warnings_as_errors?(args) do
    {switches, _args, _unknown} =
      OptionParser.parse(args, strict: [warnings_as_errors: :boolean])

    options = Mix.Project.config()[:elixirc_options] || []
    Keyword.get(switches, :warnings_as_errors, options[:warnings_as_errors] == true)
  end

  # The package's own tasks pass this switch: their report says the new calls, the tags without a ceiling
  # and the overdue ones itself. An error is always printed.
  defp quiet?(args) do
    {switches, _args, _unknown} = OptionParser.parse(args, strict: [debt_quiet: :boolean])
    Keyword.get(switches, :debt_quiet, false)
  end

  defp finish(result, app, args) do
    diagnostics = Enum.flat_map(result.messages, &Message.diagnostics(&1, app.root))

    # A manifest that cannot be written costs the next run only: every file counts as just compiled.
    kept = Map.take(result, @kept)
    manifest = %Manifest{diagnostics: diagnostics, source_paths: app.source_paths}
    _ = Manifest.write(app.manifest, struct!(manifest, kept))

    # Mix prints nothing for a custom compiler's diagnostics.
    shell = Mix.shell()
    quiet? = quiet?(args)

    for %{print?: true} = message <- result.messages,
        not (quiet? and message.reported? and message.severity != :error),
        do: shell.error(Message.printable(message))

    if result.failed > 0, do: shell.error(Messages.failed(result.failed, App.siblings(app) != []))
    if result.known > 0, do: shell.info(Messages.known(result.known))

    status =
      cond do
        Enum.any?(result.messages, &(&1.severity == :error)) -> :error
        result.compiled? -> :ok
        true -> :noop
      end

    {status, diagnostics}
  end

  @impl Mix.Task.Compiler
  def manifests, do: [App.current().manifest]

  # A callback since Elixir 1.18; on 1.17 nothing calls it, and `@impl` would warn.
  if {:diagnostics, 0} in Mix.Task.Compiler.behaviour_info(:callbacks),
    do: @impl(Mix.Task.Compiler)

  @doc false
  def diagnostics, do: Manifest.read(App.current().manifest).diagnostics

  # The app's call records go too, and those of any app that this version cannot read: the next compile
  # writes them again.
  @impl Mix.Task.Compiler
  def clean do
    app = App.current()
    _ = File.rm(app.manifest)
    _ = File.rm(app.tags_cache)
    recorded = app.calls_dir |> Calls.read_all() |> Map.keys()
    Calls.delete(app.calls_dir, Enum.filter(recorded, &App.source?(app, &1)))
    Calls.delete_unreadable(app.calls_dir)
  end
end
