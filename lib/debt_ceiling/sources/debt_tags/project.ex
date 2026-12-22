defmodule DebtCeiling.Sources.DebtTags.Project do
  @moduledoc false
  # What the `:debt_tags` source reads of the compiled Mix project, all apps of an umbrella together: the
  # call records of the rule's files, brought up to date by one forced compile when they are not, and
  # the debt tags those calls can be calls of.
  #
  # The files, the tags and the records of each app come from the compiler's own modules (`Compiler.App`,
  # `Compiler.AppTags`, `Calls`), so that both count the same calls.

  alias DebtCeiling.{Calls, Context, Join}
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Compiler.{App, AppTags}
  alias DebtCeiling.Tags.Tag

  @type t :: %{records: [Calls.t()], tags: Join.tags(), own: MapSet.t(module())}

  @named_files 3

  @doc false
  # `own` are the modules of the project itself, as opposed to its dependencies'.
  @spec read(Context.t()) :: {:ok, t()} | {:error, String.t()}
  def read(%Context{} = ctx) do
    with :ok <- check_root(ctx.root),
         apps = each_app(&%{app: &1, files: App.files(&1, ctx.config, ctx.rule)}),
         :ok <- check_compiled_here(ctx.files, apps),
         {:ok, records} <- current_records(apps),
         {:ok, tags, own} <- tags(ctx.config, apps, records) do
      {:ok, %{records: Map.values(records), tags: tags, own: own}}
    end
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

  # Calls `fun` with the project, or with each app of an umbrella, as Mix's current project: entered as
  # Mix enters it to compile it, with the umbrella's build path and lockfile.
  defp each_app(fun) do
    case Mix.Project.apps_paths() do
      nil ->
        [fun.(App.current())]

      paths ->
        shared = Keyword.delete(Mix.Project.deps_config(), :deps_path)

        for {app, path} <- Enum.sort(paths) do
          Mix.Project.in_project(app, path, [inherit_parent_config_files: true] ++ shared, fn _ ->
            fun.(App.current())
          end)
        end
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

  defp current_records(apps) do
    case load(apps) do
      {records, []} ->
        {:ok, records}

      {_records, stale} ->
        have = if length(stale) == 1, do: "has", else: "have"

        Mix.shell().info(
          "debt: #{count(stale)} #{have} no current call record; compiling again with --force"
        )

        with :ok <- compile_again() do
          {records, stale} = load(apps)
          with :ok <- check_stale(stale, records), do: {:ok, records}
        end
    end
  end

  defp load(apps) do
    for %{app: app, files: files} <- apps, reduce: {%{}, []} do
      {all_records, all_stale} ->
        {records, stale} = Calls.load(app.root, files, app.calls_dir)
        {missing, other} = Enum.split_with(stale, &match?({_file, :missing}, &1))
        # The compile that has just run may still be writing them.
        {late, still} = Calls.await(app.root, Enum.map(missing, &elem(&1, 0)), app.calls_dir)
        {all_records |> Map.merge(records) |> Map.merge(late), all_stale ++ other ++ still}
    end
  end

  # The task has compiled the project already, and Mix runs a task once: each compiler must be enabled
  # again, or nothing would compile. Warnings are not errors here, so that a strict tag does not stop
  # `mix debt_ceiling.update` from recording an agreed rise.
  defp compile_again do
    compilers = each_app(fn _app -> Mix.Project.config()[:compilers] || Mix.compilers() end)

    ["compile", "compile.all", "compile.protocols"]
    |> Enum.concat(for name <- Enum.concat(compilers), uniq: true, do: "compile.#{name}")
    |> Enum.each(&Mix.Task.reenable/1)

    case Mix.Task.run("compile", ["--force", "--no-warnings-as-errors", "--return-errors"]) do
      {:error, _diagnostics} -> {:error, "mix compile --force failed, so no call can be counted"}
      _compiled -> :ok
    end
  end

  # After a compile that succeeded, an incomplete record is all there is: the file rescued the failure
  # of one of its modules.
  defp check_stale(stale, records) do
    absent = for {file, reason} <- stale, reason in [:missing, :outdated], do: file
    failed = for {file, :errors} <- stale, do: file

    cond do
      absent != [] ->
        {:error,
         "call records are missing for #{count(absent)} (#{named(absent)}); is DebtCeiling.Tracer " <>
           "in elixirc_options[:tracers] for this environment (#{Mix.env()})?"}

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

    each_app(fn app ->
      calling = records |> Map.take(files[app.name]) |> Map.values()

      case AppTags.read(app, config.debt_tags, calling) do
        {:ok, tags, _late, _messages} -> {:ok, tags, Enum.map(App.modules(app), &elem(&1, 0))}
        {:error, messages} -> {:error, Enum.map_join(messages, "; ", &message/1)}
      end
    end)
    |> Enum.reduce_while({:ok, %{}, MapSet.new()}, fn
      {:ok, tags, own}, {:ok, all_tags, all_own} ->
        {:cont,
         {:ok, Map.merge(all_tags, tags, &whole_function/3),
          MapSet.union(all_own, MapSet.new(own))}}

      error, _acc ->
        {:halt, error}
    end)
  end

  # An app that does not depend on a config tag's module cannot see that its function has default
  # arguments, and takes the tag as written: the tag of an app that can see it is used.
  defp whole_function(
         _target,
         %Tag{arities: %Range{} = a} = one,
         %Tag{arities: %Range{} = b} = other
       ),
       do: if(Range.size(b) > Range.size(a), do: other, else: one)

  defp whole_function(_target, one, _other), do: one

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
