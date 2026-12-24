defmodule DebtCeiling.Sources.DebtTags.Project do
  @moduledoc false
  # What the `:debt_tags` source reads of the compiled Mix project, all apps of an umbrella together: the
  # call records of the rule's files, brought up to date by a compile, and by a forced one when that does
  # not do it, and the debt tags those calls can be calls of.
  #
  # The files, the tags and the records of each app come from the compiler's own modules (`Compiler.App`,
  # `Compiler.AppTags`, `Calls`), so that both count the same calls.

  alias DebtCeiling.{Baseline, Build, Calls, Context, Files, Join, Words}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Compiler.{App, AppTags, ConfigTags}
  alias DebtCeiling.Runner.Once
  alias DebtCeiling.Tags.Tag
  alias Mix.Tasks.DebtCeiling.EachApp

  @type t :: %{
          records: [Calls.t()],
          outlines: %{String.t() => Calls.outline()},
          tags: Join.tags(),
          own: MapSet.t(module()),
          missing: [Tag.t()],
          unread: [{module(), String.t()}],
          other_arities: [{Tag.target(), [Tag.target(), ...], String.t()}]
        }

  @doc false
  # `records` are those of the files that call tagged code, and `outlines` those of all files. `own` are the
  # modules of the project itself, as opposed to its dependencies', and `missing` the config's tags on
  # functions that are not there. `unread` and `other_arities` are of packages without docs
  # (`AppTags.read/4`, `ConfigTags.other_arities/3`). `glob` is for the files the source reads: the compile
  # may just have generated some.
  @spec read(Context.t(), String.t()) :: {:ok, t()} | {:error, String.t()} | Build.failure()
  def read(%Context{} = ctx, glob) do
    with :ok <- check_root(ctx.root),
         :ok <- Once.run(ctx.once, {__MODULE__, :compile}, &Build.compile/0),
         files = Files.for_rule(ctx.config, ctx.rule, glob),
         apps = EachApp.map(fn -> app(ctx) end),
         :ok <- check_compiled_here(files, apps),
         :ok <- check_tracer(apps),
         do: calls_and_tags(ctx, apps, false)
  end

  # Calls that cannot be read are as good as not recorded, though it shows only here: they too need a forced
  # compile, unless there was one (`forced?`).
  defp calls_and_tags(ctx, apps, forced?) do
    with {:ok, outlines} <- current_outlines(apps, ctx.once),
         {:ok, read} <- tags(ctx, apps, outlines) do
      {records, unreadable} = Join.calling(outlines, read.tags)
      stale = Enum.map(unreadable, &{&1, :missing})

      cond do
        stale == [] ->
          {:ok, Map.merge(read, %{records: Map.values(records), outlines: outlines})}

        forced? ->
          {:error, stale_message(stale, %{})}

        true ->
          with :ok <- force(apps, ctx.once, stale), do: calls_and_tags(ctx, apps, true)
      end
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
           "#{if is == "is", do: "it", else: "them"} out with paths: or exclude:." <>
           other_project()}
    end
  end

  # A run of a Mix project of its own (`MIX_EXS=bin/debt_ceiling/mix.exs`) compiles that project, not the
  # app, so the app's files are never among those it compiled.
  defp other_project do
    case System.get_env("MIX_EXS", "") do
      "" ->
        ""

      exs ->
        if Path.expand(exs) == Path.join(Paths.root(), "mix.exs"),
          do: "",
          else:
            " MIX_EXS=#{Words.escape_line(exs)} makes this run compile that project, not the app: debt " <>
              "tags are counted from the app's own compiled code, so run this rule without MIX_EXS."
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
  defp current_outlines(apps, once) do
    with {:stale, _outlines, stale} <- load(apps),
         :ok <- force(apps, once, stale),
         {:stale, outlines, stale} <- load(apps) do
      {:error, stale_message(stale, outlines)}
    end
  end

  defp force(apps, once, stale),
    do: Once.run(once, {__MODULE__, :force}, fn -> compile_again(apps, stale) end)

  defp load(apps) do
    {outlines, stale} =
      for %{app: app, files: files} <- apps, reduce: {%{}, []} do
        {all_outlines, all_stale} ->
          {outlines, stale} = load_files(app, files, &Calls.outlines/4, app.ebin)
          {Map.merge(all_outlines, outlines), all_stale ++ stale}
      end

    if stale == [], do: {:ok, outlines}, else: {:stale, outlines, stale}
  end

  defp load_files(app, files, load, ebin \\ nil) do
    load = &load.(app.root, &1, app.calls_dir, ebin)
    {records, stale} = load.(files)
    {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
    # The compile that has just run may still be writing them.
    {late, still} = Calls.await(Enum.map(missing, &elem(&1, 0)), load)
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
    {records, stale} = load_files(app, App.files(app), &Calls.load/4)

    for {file, :incomplete} <- stale,
        record = records[file],
        record.compiled_at >= since,
        do: Calls.write(app.calls_dir, %{record | complete: :rescued})
  end

  defp stale_message(stale, outlines) do
    case for {file, reason} <- stale, reason != :errors, do: file do
      [] ->
        failed = Enum.map(stale, &elem(&1, 0))
        {errors, advice} = Calls.describe_errors(for file <- failed, do: outlines[file].errors)

        "DebtCeiling.Tracer failed on some calls in #{count(failed)} (#{named(failed)}), so they " <>
          "cannot be counted: #{errors}. " <> advice

      files ->
        "#{count(files)} still #{if length(files) == 1, do: "has", else: "have"} no current call " <>
          "record after a forced compile (#{named(files)}). Run mix clean and try again; if an alias " <>
          "replaces mix compile, it must pass on --force."
    end
  end

  # A tag that cannot be read is an error: it would pass for one that was removed, and lower the baseline.
  defp tags(%{config: config} = ctx, apps, outlines) do
    files = Map.new(apps, &{&1.app.name, &1.files})
    baseline_tags = ctx.root |> Baseline.read(ctx.rule.name) |> AppTags.baseline_tags()

    read =
      EachApp.map(fn ->
        app = App.current()
        called = outlines |> Map.take(files[app.name]) |> Map.values() |> Calls.called_modules()

        case AppTags.read(app, config.debt_tags, called, baseline_tags) do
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

      {:ok,
       %{
         tags:
           Enum.reduce(apps, %{}, &Map.merge(&2, &1.tags, fn _, a, b -> whole_function(a, b) end)),
         own: MapSet.new(Enum.flat_map(apps, & &1.own)),
         missing: apps |> Enum.flat_map(& &1.missing) |> Enum.uniq(),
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

  defp named(files), do: files |> Enum.sort() |> Words.some()
  defp count(files), do: Words.count(files, "file")
end
