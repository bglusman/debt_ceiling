defmodule DebtCeiling.Sources.DebtTags.Project do
  @moduledoc false
  # What the `:debt_tags` source reads of the compiled Mix project, all apps of an umbrella together: the
  # call records of the rule's files, brought up to date by a compile, and by a forced one when that does
  # not do it, and the debt tags those calls can be calls of.
  #
  # The files, the tags and the records of each app come from the compiler's own modules (`Compiler.App`,
  # `Compiler.AppTags`, `Calls`), so that both count the same calls.

  alias DebtCeiling.{Build, Calls, Context, Files, Join}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Compiler.{App, AppTags, ConfigTags}
  alias DebtCeiling.Runner.Once
  alias DebtCeiling.Tags.Tag
  alias Mix.Tasks.DebtCeiling.EachApp

  @type t :: %{
          records: [Calls.t()],
          tags: Join.tags(),
          own: MapSet.t(module()),
          notes: [String.t()],
          unread: [{module(), String.t()}],
          other_arities: [{Tag.target(), [Tag.target(), ...], String.t()}]
        }

  @named_files 3

  @doc false
  # `unread` and `other_arities` are of packages without docs (`AppTags.read/4`,
  # `ConfigTags.other_arities/3`).
  # `own` are the modules of the project itself, as opposed to its dependencies'. `glob` is for the
  # files the source reads: the compile may just have generated some.
  @spec read(Context.t(), String.t()) :: {:ok, t()} | {:error, String.t()} | Build.failure()
  def read(%Context{} = ctx, glob) do
    with :ok <- check_root(ctx.root),
         :ok <- Once.run(ctx.once, {__MODULE__, :compile}, &Build.compile/0),
         files = Files.for_rule(ctx.config, ctx.rule, glob),
         apps = EachApp.map(fn -> app(ctx) end),
         :ok <- check_compiled_here(files, apps),
         :ok <- check_tracer(apps),
         {:ok, records} <- current_records(apps, ctx.once),
         {:ok, read} <- tags(ctx, apps, records) do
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
         :ok <- Once.run(once, {__MODULE__, :force}, fn -> compile_again(apps, stale) end),
         {:stale, records, stale} <- load(apps) do
      {:error, stale_message(stale, records)}
    end
  end

  defp load(apps) do
    {records, stale} =
      for %{app: app, files: files} <- apps, reduce: {%{}, []} do
        {all_records, all_stale} ->
          {records, stale} = load_files(app, files)
          {Map.merge(all_records, records), all_stale ++ stale}
      end

    if stale == [], do: {:ok, records}, else: {:stale, records, stale}
  end

  defp load_files(app, files) do
    {records, stale} = Calls.load(app.root, files, app.calls_dir)
    {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
    # The compile that has just run may still be writing them.
    {late, still} = Calls.await(app.root, Enum.map(missing, &elem(&1, 0)), app.calls_dir)
    {Map.merge(records, late), other ++ still}
  end

  defp compile_again(apps, stale) do
    have = if length(stale) == 1, do: "has", else: "have"

    Mix.shell().info(
      "debt: #{count(stale)} #{have} no current call record; compiling again with --force"
    )

    since = System.os_time()

    with :ok <- Build.force() do
      Enum.each(apps, &accept_rescued(&1.app, since))
    end
  end

  # The tracer marks the record of a file that rescues the failure of one of its modules when the compile
  # ends, but not when `compile.elixir` was run directly, as by an alias. A forced compile that succeeded
  # then shows that the record it wrote is all there will be of this version of the file. All of the app's
  # files are looked at, for the run's other rules. A record that cannot be written stays incomplete.
  defp accept_rescued(app, since) do
    {records, stale} = load_files(app, App.files(app))

    for {file, :incomplete} <- stale,
        record = records[file],
        record.compiled_at >= since,
        do: Calls.write(app.calls_dir, %{record | complete: :rescued})
  end

  defp stale_message(stale, records) do
    case for {file, reason} <- stale, reason != :errors, do: file do
      [] ->
        failed = Enum.map(stale, &elem(&1, 0))

        "DebtCeiling.Tracer failed on some calls in #{count(failed)} (#{named(failed)}), so they " <>
          "cannot be counted: #{hd(records[hd(failed)].errors)}. This is a bug in debt_ceiling: " <>
          "please report it at https://github.com/bglusman/debt_ceiling/issues."

      files ->
        "#{count(files)} still #{if length(files) == 1, do: "has", else: "have"} no current call " <>
          "record after a forced compile (#{named(files)}). Run mix clean and try again; if an alias " <>
          "replaces mix compile, it must pass on --force."
    end
  end

  # A tag that cannot be read is an error: it would pass for one that was removed, and lower the baseline.
  defp tags(%{config: config} = ctx, apps, records) do
    files = Map.new(apps, &{&1.app.name, &1.files})
    baseline_tags = AppTags.baseline_tags(ctx.root, ctx.rule.name)

    read =
      EachApp.map(fn ->
        app = App.current()
        calling = records |> Map.take(files[app.name]) |> Map.values()

        case AppTags.read(app, config.debt_tags, calling, baseline_tags) do
          {:ok, %{tags: tags, unread: unread}} ->
            own = Enum.map(App.modules(app), &elem(&1, 0))
            others = ConfigTags.other_arities(app, config.debt_tags, unread)
            missing = ConfigTags.missing(app, config.debt_tags)

            {:ok,
             %{tags: tags, own: own, missing: missing, unread: unread, other_arities: others}}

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
         notes: Enum.map(missing, &ConfigTags.text/1),
         unread: apps |> Enum.flat_map(& &1.unread) |> Enum.uniq(),
         other_arities: apps |> Enum.flat_map(& &1.other_arities) |> Enum.uniq()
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
