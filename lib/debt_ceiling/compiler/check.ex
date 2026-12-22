defmodule DebtCeiling.Compiler.Check do
  @moduledoc false
  # One run of the `:debt_ceiling` compiler for an app: joins the app's call records with the debt tags
  # and compares the call sites with the baseline.
  #
  # Every run judges all of the app's files, not only those just compiled: a tag added in another app
  # makes calls debt in files that did not change.
  #
  # In an umbrella each app is checked right after it is compiled, before the apps that depend on it. So
  # a new call may depend on files of those apps that changed and are about to be compiled: it is then
  # undecided. Its key is kept in the app's manifest, and the check of the app that compiles the last of
  # those files decides it.

  alias DebtCeiling.{Baseline, Calls, Config, Join, Rule}
  alias DebtCeiling.Compiler.{App, AppTags, Manifest, Message, Messages, NewCalls, PrivateTags}

  @type result :: %{
          messages: [Message.t()],
          known: non_neg_integer(),
          failed: non_neg_integer(),
          compiled?: boolean(),
          files: %{String.t() => Manifest.file()},
          missing: %{String.t() => integer() | nil},
          undecided: [[String.t()]]
        }

  # The debt rule's source, by name: a config without such a rule gets the default name.
  @source DebtCeiling.Sources.DebtTags
  @default_rule :debt_calls

  # How long to wait for records still being written: `@attempts` times `@pause` ms.
  @attempts 15
  @pause 20

  @doc false
  # `known` is the number of known call sites in files just compiled, `failed` that of the new calls
  # that fail the compile (only with `warnings_as_errors?`), and `files`, `missing` and
  # `undecided` what the manifest keeps.
  @spec run(App.t(), Config.t(), Manifest.t(), boolean()) :: result()
  def run(%App{} = app, %Config{} = config, %Manifest{} = manifest, warnings_as_errors?) do
    {rule, tier} = rule(config)
    files = App.files(app, config, rule)
    {all_records, all_stale} = load(app, App.files(app), manifest)
    compiled = compiled(all_records, manifest)

    # The files the rule does not count are only searched for tags on private functions.
    records = Map.take(all_records, files)
    counted = MapSet.new(files)
    stale = for {file, _reason} = entry <- all_stale, file in counted, do: entry
    if deleted?(app, manifest), do: Calls.prune(app.root, app.calls_dir)

    context = %{
      app: app,
      config: config,
      rule: rule,
      named: %{name: rule.name, tier: tier},
      files: files,
      records: records,
      missing: for({file, :missing} <- stale, do: file),
      unsure: for({file, reason} <- stale, reason != :incomplete, do: file),
      pending: pending(app),
      compiled: compiled,
      fail?: fn tag -> warnings_as_errors? and (tag.strict or config.warnings == :compiler) end
    }

    result = %{
      messages: [],
      known: 0,
      failed: 0,
      compiled?: compiled != MapSet.new(),
      files: manifest_files(app, all_records, manifest, compiled),
      missing: for({file, :missing} <- all_stale, into: %{}, do: {file, mtime(app, file)}),
      undecided: []
    }

    calling = Map.values(records) ++ Map.values(context.pending.records)

    case AppTags.read(app, config.debt_tags, calling) do
      {:ok, tags, tag_messages} ->
        judged = judge(context, tags)

        messages =
          unrecorded(stale) ++
            dropped(stale, records) ++
            tag_messages ++ private_tags(result.files) ++ judged.messages

        Map.merge(result, %{judged | messages: messages})

      {:error, messages} ->
        %{result | messages: messages}
    end
  end

  # Without a rule the calls are still compared with the default rule's baseline, if there is one, but
  # there is no tier: nothing refuses a rise.
  defp rule(config) do
    case Enum.find(config.rules, &(&1.source == @source)) do
      nil ->
        {Rule.new(name: @default_rule, source: @source, policy: :ceiling, tier: :hard), nil}

      rule ->
        {rule, rule.tier}
    end
  end

  # The parallel compiler may count a file as done just before the tracer writes its record, so a
  # missing record is waited for, if its file could have been compiled just now: another file was, or
  # the file is not as it was when its record was missing last time.
  defp load(app, files, manifest) do
    {records, stale} = Calls.load(app.root, files, app.calls_dir)
    compiled? = compiled(records, manifest) != MapSet.new()

    awaited =
      for {file, :missing} <- stale,
          compiled? or not is_map_key(manifest.missing, file) or
            manifest.missing[file] != mtime(app, file),
          do: file

    {late, still} = await(app, awaited, @attempts)
    {Map.merge(records, late), Enum.reject(stale, fn {file, _} -> file in awaited end) ++ still}
  end

  defp await(_app, [], _attempts), do: {%{}, []}
  defp await(_app, files, 0), do: {%{}, Enum.map(files, &{&1, :missing})}

  defp await(app, files, attempts) do
    Process.sleep(@pause)
    {records, stale} = Calls.load(app.root, files, app.calls_dir)
    {late, still} = await(app, for({file, :missing} <- stale, do: file), attempts - 1)
    {Map.merge(records, late), Enum.reject(stale, &match?({_, :missing}, &1)) ++ still}
  end

  defp mtime(app, file) do
    case File.stat(Path.join(app.root, file), time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      {:error, _} -> nil
    end
  end

  # A file with a module that failed to compile, in a compile that succeeded, rescued the failure: its
  # record is all there is.
  defp unrecorded(stale) do
    case for {file, reason} <- stale, reason in [:missing, :outdated], do: file do
      [] -> []
      files -> [Messages.unrecorded(Enum.sort(files))]
    end
  end

  defp dropped(stale, records) do
    case for {file, :errors} <- stale, do: {file, records[file].errors} do
      [] -> []
      files -> [Messages.dropped(Enum.sort(files))]
    end
  end

  # The undecided new calls of the umbrella's other apps: their keys, and the records of their files.
  # A file that changed again is left to its own app's next check.
  defp pending(app) do
    keys = app |> App.other_manifests() |> Enum.flat_map(&Manifest.read(&1).undecided)
    {records, stale} = Calls.load(app.root, Enum.uniq(Enum.map(keys, &hd/1)), app.calls_dir)
    changed = for {file, :outdated} <- stale, do: file
    %{keys: MapSet.new(keys), records: Map.drop(records, changed)}
  end

  defp deleted?(app, manifest) do
    manifest.files |> Map.keys() |> Enum.any?(&(not File.regular?(Path.join(app.root, &1))))
  end

  defp compiled(records, manifest) do
    for {file, record} <- records,
        manifest.files[file][:compiled_at] != record.compiled_at,
        into: MapSet.new(),
        do: file
  end

  defp manifest_files(app, records, manifest, compiled) do
    Map.new(records, fn {file, record} ->
      if file in compiled do
        tags =
          case File.read(Path.join(app.root, file)) do
            {:ok, source} -> PrivateTags.scan(source)
            {:error, _} -> []
          end

        {file, %{compiled_at: record.compiled_at, private_tags: tags}}
      else
        {file, manifest.files[file]}
      end
    end)
  end

  defp private_tags(files) do
    for {file, %{private_tags: tags}} <- Enum.sort(files),
        {line, name} <- tags,
        do: Messages.private_tag(file, line, name)
  end

  defp judge(%{app: app, rule: rule} = context, tags) do
    case Baseline.read(app.root, rule.name) do
      {:ok, committed} ->
        judge(context, tags, committed)

      :missing ->
        judge(context, tags, :missing)

      {:error, reason} ->
        problem =
          if reason == :conflict,
            do:
              "#{Baseline.relative_path(rule.name)} has merge conflict markers; run mix " <>
                "debt_ceiling.update",
            else: reason

        message = Messages.problem("#{problem} (new calls of tagged code are not checked)")
        %{messages: [message], known: 0, failed: 0, undecided: []}
    end
  end

  defp judge(%{named: named, pending: pending} = context, tags, committed) do
    others =
      Enum.filter(sites(pending.records, context, tags), &(Join.site_key(&1) in pending.keys))

    %{new: new, known: known, unset: unset} =
      NewCalls.judge(
        sites(context.records, context, tags) ++ others,
        committed,
        &totals(&1, context, tags, committed)
      )

    own? = fn site -> is_map_key(context.records, site.file) end
    undecided = for %{verdict: {:undecided, _}, sites: [site | _]} <- new, own?.(site), do: site

    # Another app's call is only taken up to say what it said it could not.
    new =
      Enum.filter(new, fn %{sites: [site | _], verdict: verdict} ->
        own?.(site) or not match?({kind, _files} when kind in [:undecided, :unknown], verdict)
      end)

    # A call that does not certainly raise the ceiling never fails a compile.
    new = Enum.map(new, &{&1, NewCalls.rise?(&1) and context.fail?.(&1.tag)})

    unset_messages =
      unset
      |> Enum.filter(own?)
      |> Enum.group_by(& &1.callee_tag)
      |> Enum.sort_by(fn {tag, _sites} -> Join.callee_name(tag.target) end)
      |> Enum.map(fn {tag, sites} -> Messages.unset(tag, sites, named, context.app.name) end)

    %{
      messages:
        unset_messages ++
          Enum.map(new, fn {new, fails?} -> Messages.new_call(new, named, fails?) end),
      known: Enum.count(known, &(&1.file in context.compiled)),
      failed: Enum.sum(for {%{sites: sites}, true} <- new, do: length(sites)),
      undecided: Enum.map(undecided, &Join.site_key/1)
    }
  end

  defp sites(records, %{rule: rule}, tags) do
    options = Keyword.take(rule.opts, [:count_macro_generated])
    records |> Map.values() |> Join.call_sites(tags, options)
  end

  # The whole project's totals. Other apps' files are read only here, when there is a new call.
  defp totals(callees, %{app: app, config: config, rule: rule} = context, tags, committed) do
    others = App.source_files(config, rule) -- context.files
    {recorded, stale} = Calls.load(app.root, others, app.calls_dir)
    with_reason = fn reason -> for {file, ^reason} <- stale, do: file end
    {changed, settled} = Map.split(recorded, with_reason.(:outdated))

    NewCalls.totals(
      callees,
      settled |> Map.merge(context.records) |> sites(context, tags),
      committed,
      %{
        changed: sites(changed, context, tags),
        unrecorded: with_reason.(:missing) ++ context.missing,
        unsure: with_reason.(:errors) ++ context.unsure
      }
    )
  end
end
