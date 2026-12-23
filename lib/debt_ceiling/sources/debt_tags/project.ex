defmodule DebtCeiling.Sources.DebtTags.Project do
  @moduledoc false
  # What the `:debt_tags` source reads of the compiled Mix project, all apps of an umbrella together: the
  # call records of the rule's files, brought up to date by a compile, and by a forced one when that does
  # not do it, and the debt tags those calls can be calls of.
  #
  # The files, the tags and the records of each app come from the compiler's own modules (`Compiler.App`,
  # `Compiler.AppTags`, `Calls`), so that both count the same calls.

  alias DebtCeiling.{Calls, Context, Files, Join}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Compiler.{App, AppTags, ConfigTags, Manifest}
  alias DebtCeiling.Runner.Once
  alias DebtCeiling.Tags.Tag
  alias Mix.Tasks.DebtCeiling.EachApp

  @type t :: %{
          records: [Calls.t()],
          tags: Join.tags(),
          own: MapSet.t(module()),
          notes: [String.t()]
        }

  @named_files 3

  @doc false
  # `own` are the modules of the project itself, as opposed to its dependencies'. `glob` is for the
  # files the source reads: the compile may just have generated some.
  @spec read(Context.t(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def read(%Context{} = ctx, glob) do
    with :ok <- check_root(ctx.root),
         :ok <- Once.run(ctx.once, {__MODULE__, :compile}, fn -> compile([]) end),
         files = Files.for_rule(ctx.config, ctx.rule, glob),
         apps = EachApp.map(fn -> app(ctx) end),
         :ok <- check_compiled_here(files, apps),
         :ok <- check_tracer(apps),
         {:ok, records} <- current_records(apps, ctx.once),
         {:ok, read} <- tags(ctx.config, apps, records) do
      {:ok, Map.put(read, :records, Map.values(records))}
    end
  end

  defp app(ctx) do
    app = App.current()
    %{app: app, files: App.files(app, ctx.config, ctx.rule), tracer?: tracer?()}
  end

  # Set in `mix.exs`, or for the whole VM (`Code.put_compiler_option/2`).
  defp tracer? do
    options = Mix.Project.config()[:elixirc_options] || []

    DebtCeiling.Tracer in List.wrap(options[:tracers]) or
      DebtCeiling.Tracer in Code.get_compiler_option(:tracers)
  end

  # The records are of one Mix project, with paths relative to its root: read for another directory,
  # none would be found.
  defp check_root(root) do
    cond do
      Paths.calls_dir() == nil ->
        {:error, "debt tags are read from a compiled Mix project, and there is none in #{root}"}

      Paths.root() != Path.expand(root) ->
        {:error,
         "debt tags are counted for the Mix project at #{Paths.root()}, not for #{root}: run " <>
           "this in the project's root (the umbrella's in an umbrella)"}

      true ->
        :ok
    end
  end

  # No compile gives these files a record, so none is tried.
  defp check_compiled_here(files, apps) do
    case files -- Enum.flat_map(apps, & &1.files) do
      [] ->
        :ok

      files ->
        {is, its} = if length(files) == 1, do: {"is", "its"}, else: {"are", "their"}

        {:error,
         "#{count(files)} of this rule #{is} not compiled in this environment (#{Mix.env()}), so " <>
           "#{its} calls cannot be counted: #{named(files)}. Run this in the environment that " <>
           "compiles #{if is == "is", do: "it", else: "them"} (MIX_ENV=test, say), or leave " <>
           "#{if is == "is", do: "it", else: "them"} out with paths: or exclude:."}
    end
  end

  # The records of a project that lost its tracer stay as they were: they match files that did not
  # change, though the calls in them may have (in a template, say).
  defp check_tracer(apps) do
    case Enum.flat_map(apps, &if(&1.tracer?, do: [], else: &1.files)) do
      [] ->
        :ok

      files ->
        {:error,
         "call records are missing for #{count(files)} (#{named(files)}); is DebtCeiling.Tracer " <>
           "in elixirc_options[:tracers] for this environment (#{Mix.env()})?"}
    end
  end

  # A forced compile that has run does not run again for the run's next rule: what it left is all there
  # is.
  defp current_records(apps, once) do
    with {:stale, _records, stale} <- load(apps),
         :ok <- Once.run(once, {__MODULE__, :force}, fn -> compile_again(stale) end),
         {:stale, records, stale} <- load(apps),
         :ok <- check_stale(stale, records) do
      {:ok, records}
    end
  end

  defp load(apps) do
    {records, stale} =
      for %{app: app, files: files} <- apps, reduce: {%{}, []} do
        {all_records, all_stale} ->
          {records, stale} = Calls.load(app.root, files, app.calls_dir)
          {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
          # The compile that has just run may still be writing them.
          {late, still} = Calls.await(app.root, Enum.map(missing, &elem(&1, 0)), app.calls_dir)
          records = Map.merge(records, late)
          stale = Enum.reject(other ++ still, &rescued?(&1, records, app))
          {Map.merge(all_records, records), all_stale ++ stale}
      end

    if stale == [], do: {:ok, records}, else: {:stale, records, stale}
  end

  # The app's compiler saw this incomplete record after a compile that succeeded: the file rescued the
  # failure of one of its modules, and another compile gives the same.
  defp rescued?({file, :incomplete}, records, app),
    do: Manifest.vouches?(Manifest.read(app.manifest), records[file])

  defp rescued?(_stale, _records, _app), do: false

  defp compile_again(stale) do
    have = if length(stale) == 1, do: "has", else: "have"

    Mix.shell().info(
      "debt: #{count(stale)} #{have} no current call record; compiling again with --force"
    )

    enable_compilers()
    compile(["--force"])
  end

  # Without `--return-errors`: what the task returns may be the result of another one (the last step of an
  # alias, an umbrella's protocol consolidation), but a compile that fails always exits.
  #
  # Warnings are not errors here, so that a strict tag does not stop `mix debt_ceiling.update` from
  # recording an agreed rise.
  defp compile(args) do
    _ = Mix.Task.run("compile", args ++ ["--no-warnings-as-errors"])
    :ok
  catch
    # Mix has printed the errors. The compilers are enabled for a later run in this VM, which would
    # otherwise take the project for compiled.
    :exit, {:shutdown, _status} ->
      enable_compilers()

      {:error,
       "the project does not compile (see the errors above), so its calls cannot be counted"}

    kind, reason ->
      enable_compilers()

      {:error,
       "compiling the project failed, so its calls cannot be counted: " <>
         Exception.format_banner(kind, reason, __STACKTRACE__)}
  end

  # Mix runs a task once: each compiler must be enabled again, or nothing would compile.
  defp enable_compilers do
    compilers = EachApp.map(fn -> Mix.Project.config()[:compilers] || Mix.compilers() end)

    ["compile", "compile.all", "compile.protocols"]
    |> Enum.concat(for name <- Enum.concat(compilers), uniq: true, do: "compile.#{name}")
    |> Enum.each(&Mix.Task.reenable/1)
  end

  # After a forced compile that succeeded, an incomplete record is all there is.
  defp check_stale(stale, records) do
    absent = for {file, reason} <- stale, reason in [:missing, :outdated], do: file
    failed = for {file, :errors} <- stale, do: file

    cond do
      absent != [] ->
        {:error,
         "#{count(absent)} still #{if length(absent) == 1, do: "has", else: "have"} no current call " <>
           "record after a forced compile (#{named(absent)}). Run mix clean and try again; if an alias " <>
           "replaces mix compile, it must pass on --force."}

      failed != [] ->
        {:error,
         "DebtCeiling.Tracer failed on some calls in #{count(failed)} (#{named(failed)}), so they " <>
           "cannot be counted: #{hd(records[hd(failed)].errors)}. This is a bug in debt_ceiling: " <>
           "please report it at https://github.com/bglusman/debt_ceiling/issues."}

      true ->
        :ok
    end
  end

  defp tags(config, apps, records) do
    files = Map.new(apps, &{&1.app.name, &1.files})

    read =
      EachApp.map(fn ->
        app = App.current()
        calling = records |> Map.take(files[app.name]) |> Map.values()

        case AppTags.read(app, config.debt_tags, calling) do
          {:ok, tags, _late, _messages} ->
            own = Enum.map(App.modules(app), &elem(&1, 0))
            {:ok, %{tags: tags, own: own, missing: ConfigTags.missing(app, config.debt_tags)}}

          {:error, messages} ->
            {:error, Enum.map_join(messages, "; ", &message/1)}
        end
      end)

    with nil <- Enum.find(read, &match?({:error, _message}, &1)) do
      apps = Enum.map(read, &elem(&1, 1))
      missing = apps |> Enum.flat_map(& &1.missing) |> Enum.uniq()

      {:ok,
       %{
         tags:
           Enum.reduce(apps, %{}, &Map.merge(&2, &1.tags, fn _, a, b -> whole_function(a, b) end)),
         own: MapSet.new(Enum.flat_map(apps, & &1.own)),
         notes: Enum.map(missing, &ConfigTags.text/1)
       }}
    end
  end

  # An app that does not depend on a config tag's module cannot see that its function has default
  # arguments, and takes the tag as written: the tag of an app that can see it is used.
  defp whole_function(%Tag{arities: %Range{} = a} = one, %Tag{arities: %Range{} = b} = other),
    do: if(Range.size(b) > Range.size(a), do: other, else: one)

  defp whole_function(one, _other), do: one

  # The compiler's messages start with what they are about.
  defp message(%{text: text}), do: String.replace_prefix(text, "debt: ", "")

  defp named(files) do
    case files |> Enum.sort() |> Enum.split(@named_files) do
      {files, []} -> Enum.join(files, ", ")
      {files, rest} -> "#{Enum.join(files, ", ")} and #{length(rest)} more"
    end
  end

  defp count([_file]), do: "1 file"
  defp count(files), do: "#{length(files)} files"
end
