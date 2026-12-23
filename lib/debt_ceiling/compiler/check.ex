defmodule DebtCeiling.Compiler.Check do
  @moduledoc false
  # One run of the `:debt_ceiling` compiler for an app: joins the app's call records with the debt tags
  # and compares the call sites with the baseline.
  #
  # Every run judges all of the app's files, not only those just compiled: a tag added in another app
  # makes calls debt in files that did not change.
  #
  # In an umbrella each app is checked right after it is compiled, before the apps that depend on it. A
  # verdict on a new call is given only when those cannot change it: when the total is above the ceiling
  # by the current records alone, or every counted file of every app has one. (A file that no app
  # compiles in this environment never will: its baseline rows count instead.) Until then the call is
  # undecided and fails nothing. Its key is kept in the app's manifest, and the first later app whose
  # check can decide it does, at the latest the last one compiled.

  alias DebtCeiling.{Baseline, Calls, Config, Deadlines, Files, Join, ManyFiles, Rule, Tags}
  alias DebtCeiling.Compiler.{App, AppTags, ConfigTags, Manifest, Message, Messages}
  alias DebtCeiling.Compiler.{NewCalls, PrivateTags}
  alias DebtCeiling.Policy.Ceiling, as: CeilingPolicy
  alias DebtCeiling.Tags.Tag

  @type result :: %{
          messages: [Message.t()],
          known: non_neg_integer(),
          failed: non_neg_integer(),
          compiled?: boolean(),
          files: %{String.t() => Manifest.file()},
          missing: %{String.t() => integer() | nil},
          undecided: %{[String.t()] => {boolean(), Tag.t() | nil}},
          no_docs: [String.t()]
        }

  # The debt rule's source, by name: a config without such a rule gets the default name.
  @source DebtCeiling.Sources.DebtTags
  @default_rule :debt_calls

  @overdue_lines 10

  @doc false
  # `known` is the number of known call sites in files just compiled, `failed` that of the new calls
  # that fail the compile (only with `warnings_as_errors?`), and `files`, `missing`,
  # `undecided` and `no_docs` what the manifest keeps.
  @spec run(App.t(), Config.t(), Manifest.t(), boolean(), Date.t()) :: result()
  def run(app, config, manifest, warnings_as_errors?, today \\ Date.utc_today())

  def run(%App{} = app, %Config{} = config, %Manifest{} = manifest, warnings_as_errors?, today) do
    {rule, tier} = rule(config)
    listed = App.listed(app)
    files = App.files(app, config, rule, listed)
    {all_outlines, all_stale} = load(app, App.all(listed), manifest)
    compiled = compiled(all_outlines, manifest)

    # The files the rule does not count are only searched for tags on private functions.
    outlines = Map.take(all_outlines, files)
    counted = MapSet.new(files)
    stale = for {file, _reason} = entry <- all_stale, file in counted, do: entry
    if deleted?(app, manifest), do: Calls.prune(app.root, app.calls_dir)

    result = %{
      messages: [],
      known: 0,
      failed: 0,
      compiled?: compiled != MapSet.new(),
      files: manifest_files(app, all_outlines, manifest, compiled),
      missing: for({file, :missing} <- all_stale, into: %{}, do: {file, mtime(app, file)}),
      undecided: %{},
      no_docs: []
    }

    pending = pending(app)
    called = Calls.called_modules(Map.values(outlines) ++ Map.values(pending.records))

    committed = Baseline.read(app.root, rule.name)
    baseline_tags = AppTags.baseline_tags(committed)

    case AppTags.read_all(app, config.debt_tags, called, baseline_tags) do
      {:ok, tags, late, no_docs, tag_messages} ->
        # The calls of the other apps' tags too: what they left undecided is judged by the whole total.
        {records, unreadable} = Join.calling(outlines, Map.merge(tags, pending.tags))
        stale = unread(stale, unreadable)

        context = %{
          app: app,
          config: config,
          rule: rule,
          named: %{name: rule.name, tier: tier, allow: CeilingPolicy.allowance(rule)},
          committed: committed,
          files: files,
          # Those of the files that call tagged code.
          records: records,
          outdated: for({file, :outdated} <- stale, do: file),
          unsure: for({file, reason} <- stale, reason != :incomplete, do: file),
          pending: pending,
          late: late,
          compiled: compiled,
          warnings_as_errors?: warnings_as_errors?
        }

        judged = judge(context, tags)
        no_docs = no_docs(no_docs, context)

        messages =
          unrecorded(stale, outlines) ++
            dropped(stale, outlines) ++
            Enum.map(no_docs, &elem(&1, 1)) ++
            tag_messages ++
            missing_functions(app, config, called) ++
            private_tags(result.files) ++
            overdue(context, tags, today) ++ paths(config, rule, tier) ++ judged.messages

        result
        |> Map.merge(%{judged | messages: messages})
        |> Map.put(:no_docs, Enum.map(no_docs, &elem(&1, 0)))

      {:error, messages} ->
        %{result | messages: messages}
    end
  end

  # A rule that reads the default paths, none of which exists, counts nothing, and `mix debt_ceiling` fails it.
  # (A path that the config names and that is not there is for that task alone.) Without a rule nothing
  # counts.
  defp paths(_config, _rule, nil), do: []

  defp paths(config, rule, _tier) do
    with true <- is_nil(rule.paths) and config.default_paths?,
         {:error, message} <- Files.check_paths(config, rule) do
      [Messages.reported_problem(message)]
    else
      _ -> []
    end
  end

  # A record whose calls cannot be read is worth no more than one that is not there.
  defp unread(stale, unreadable) do
    Enum.sort(
      Enum.reject(stale, fn {file, _reason} -> file in unreadable end) ++
        Enum.map(unreadable, &{&1, :missing})
    )
  end

  # The calls of overdue tags in the app's files just compiled, also those the baseline has. Neither the
  # baseline nor a later app changes what is said of them. They are old news, so past the first lines
  # there is only a number: what the reader has just done must not drown in them.
  defp overdue(%{records: records, compiled: compiled, config: config} = context, tags, today) do
    {shown, rest} =
      records
      |> Map.take(MapSet.to_list(compiled))
      |> sites(context, tags)
      |> Enum.group_by(&{&1.file, &1.callee_tag})
      |> Enum.flat_map(fn {{_file, tag}, sites} ->
        if days = Deadlines.days_overdue(tag, today), do: [{tag, days, sites}], else: []
      end)
      |> Enum.sort_by(fn {tag, days, [site | _]} ->
        {Deadlines.on_due(tag, config) != :fail, -days, site.file, site.line}
      end)
      |> Enum.split(@overdue_lines)

    silent = for {_tag, days, sites} <- rest, do: %{Messages.overdue(sites, days) | print?: false}
    more = Enum.sum(for {_tag, _days, sites} <- rest, do: length(sites))

    for({_tag, days, sites} <- shown, do: Messages.overdue(sites, days)) ++
      if(more > 0, do: [Messages.more_overdue(more)], else: []) ++ silent
  end

  # In an umbrella only by the apps that have or call the module, not by each app.
  defp missing_functions(app, config, called) do
    concerned? =
      if App.siblings(app) == [] do
        fn _module -> true end
      else
        own = for {module, _beam} <- App.modules(app), do: module
        concerned = MapSet.new(own ++ called)
        &(&1 in concerned)
      end

    for tag <- ConfigTags.missing(app, config.debt_tags, App.undeclared(app)),
        concerned?.(elem(tag.target, 0)),
        do: Messages.problem(ConfigTags.text(tag))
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

  # The parallel compiler may count a file as done just before the tracer writes its record, and the
  # tracer does not always wait for that (`Calls.load/4`), so a missing record is waited for, if its file
  # could have been compiled just now: another file was, or the file is not as it was when its record was
  # missing last time.
  defp load(app, files, manifest) do
    load = &Calls.outlines(app.root, &1, app.calls_dir, app.ebin)
    {outlines, stale} = load.(files)
    compiled? = compiled(outlines, manifest) != MapSet.new()

    awaited =
      for {file, :missing} <- stale,
          compiled? or not is_map_key(manifest.missing, file) or
            manifest.missing[file] != mtime(app, file),
          do: file

    {late, still} = Calls.await(awaited, load)
    {Map.merge(outlines, late), Enum.reject(stale, fn {file, _} -> file in awaited end) ++ still}
  end

  defp mtime(app, file) do
    case ManyFiles.stat(Path.join(app.root, file)) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      {:error, _} -> nil
    end
  end

  # An incomplete record is of a compile that succeeded, or this compiler would not run: the file rescued
  # the failure of its module, though the record does not say so yet.
  # An outdated record that is not among the outlines is of another version of this package.
  defp unrecorded(stale, outlines) do
    {other_version, files} =
      for({file, reason} <- stale, reason in [:missing, :outdated], do: {file, reason})
      |> Enum.split_with(fn {file, reason} ->
        reason == :outdated and not is_map_key(outlines, file)
      end)

    if(other_version == [], do: [], else: [Messages.other_version(length(other_version))]) ++
      if files == [],
        do: [],
        else: [Messages.unrecorded(Enum.sort(Enum.map(files, &elem(&1, 0))))]
  end

  defp dropped(stale, outlines) do
    case for {file, :errors} <- stale, do: {file, outlines[file].errors} do
      [] -> []
      files -> [Messages.dropped(Enum.sort(files))]
    end
  end

  # Missing docs hide tags, and `mix debt_ceiling` refuses to count without them. Here that is only said:
  # the compiler warns of what it can see. It is not said when nothing counts the tags. In an umbrella the
  # first check of a `mix` that needs an app's docs says it, and the later ones do not repeat it.
  defp no_docs(no_docs, %{committed: committed, named: %{tier: tier}, pending: pending}) do
    if tier == nil and committed == :missing do
      []
    else
      told =
        for {_path, manifest} <- pending.manifests,
            Manifest.this_vm?(manifest),
            name <- manifest.no_docs,
            do: name

      for {name, message} <- no_docs,
          name not in told,
          do: {name, %{message | severity: :warning}}
    end
  end

  # The new calls that the umbrella's other apps left undecided in this run of Mix: their keys, their tags
  # and the records of their files. A file that changed again is left to its own app's next check.
  defp pending(app) do
    manifests = Map.new(App.other_manifests(app), &{&1, Manifest.read(&1)})

    keys =
      for {_path, manifest} <- manifests,
          Manifest.this_vm?(manifest),
          entry <- manifest.undecided,
          into: %{},
          do: entry

    files = keys |> Map.keys() |> Enum.map(&hd/1) |> Enum.uniq()
    {records, stale} = Calls.load(app.root, files, app.calls_dir)
    changed = for {file, :outdated} <- stale, do: file
    tags = Join.at_every_arity(for {_key, {_errors?, %Tag{} = tag}} <- keys, do: tag)
    %{manifests: manifests, keys: keys, tags: tags, records: Map.drop(records, changed)}
  end

  # What this check decided is not for the next app to say again.
  defp settle(%{manifests: manifests}, decided) do
    for {path, %{undecided: before} = manifest} <- manifests,
        Manifest.this_vm?(manifest),
        left = Map.drop(before, decided),
        left != before,
        do: Manifest.write(path, %{manifest | undecided: left})

    :ok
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
    scanned =
      compiled
      |> MapSet.to_list()
      |> ManyFiles.map(fn file ->
        case ManyFiles.read(Path.join(app.root, file)) do
          {:ok, source} -> {file, PrivateTags.scan(source)}
          {:error, _} -> {file, []}
        end
      end)

    for {file, tags} <- scanned,
        into: Map.take(manifest.files, Map.keys(records)),
        do: {file, %{compiled_at: records[file].compiled_at, private_tags: tags}}
  end

  defp private_tags(files) do
    for {file, %{private_tags: tags}} <- Enum.sort(files),
        {line, name} <- tags,
        do: Messages.private_tag(file, line, name)
  end

  defp judge(%{committed: committed, rule: rule} = context, tags) do
    case committed do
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
        %{messages: [message], known: 0, failed: 0, undecided: %{}}
    end
  end

  defp judge(%{named: named, pending: pending} = context, tags, committed) do
    others =
      Enum.filter(
        sites(pending.records, context, Map.merge(tags, pending.tags)),
        &is_map_key(pending.keys, Join.site_key(&1))
      )

    %{new: new, known: known, unset: unset} =
      NewCalls.judge(
        sites(context.records, context, tags) ++ others,
        committed,
        &project(&1, context)
      )

    own? = fn site -> is_map_key(context.records, site.file) end
    {decided, undecided} = Enum.split_with(new, &NewCalls.final?/1)
    settle(pending, Enum.map(decided, &Join.site_key(hd(&1.sites))))

    # Another app's call is only taken up to say what it said it could not.
    new = Enum.filter(new, &(own?.(hd(&1.sites)) or NewCalls.final?(&1)))
    named = Map.put(named, :total, total_with(committed, new))
    new = Enum.map(new, &{&1, fails?(&1, context)})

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
      undecided:
        for(
          %{tag: tag, sites: [site | _]} <- undecided,
          own?.(site),
          into: %{},
          do: {Join.site_key(site), {context.warnings_as_errors?, final_tag(tag, context.late)}}
        )
    }
  end

  # What the rule's total would be with the new calls that certainly raise a ceiling: the committed total
  # and, for each callee, the rise of its ceiling. Calls that moved add nothing, and falls elsewhere are
  # not known here.
  defp total_with(committed, new) do
    total =
      if committed == :missing, do: 0, else: committed |> Join.zero_tags() |> Baseline.total()

    rises =
      new
      |> Enum.filter(&NewCalls.rise?/1)
      |> Enum.uniq_by(&Join.callee_name(&1.tag.target))
      |> Enum.map(fn %{ceiling: ceiling, verdict: {_kind, new_total}} -> new_total - ceiling end)

    total + Enum.sum(rises)
  end

  # The tag of an app that this one does not declare may be gone once that app is compiled: the app that
  # decides reads it again, which it can as an app of the umbrella.
  defp final_tag(tag, late),
    do: if(is_map_key(late, Join.callee_name(tag.target)), do: nil, else: tag)

  # A call that does not certainly raise the ceiling never fails a compile. Whether warnings are errors
  # is for the app of the call: Mix compiles a dependency with `--no-warnings-as-errors`.
  defp fails?(%{tag: tag, sites: [site | _]} = new, context) do
    {warnings_as_errors?, _tag} =
      Map.get(context.pending.keys, Join.site_key(site), {context.warnings_as_errors?, tag})

    warnings_as_errors? and NewCalls.rise?(new) and
      Tags.strict?(tag, context.config.strict)
  end

  defp sites(records, %{rule: rule}, tags) do
    options = Keyword.take(rule.opts, [:count_macro_generated])
    records |> Map.values() |> Join.call_sites(tags, options)
  end

  # What is known of the whole project's calls, for new calls of `new_tags`. Other apps' files are read
  # only here, when there is a new call.
  defp project(new_tags, %{app: app} = context) do
    others = App.source_files(context.config, context.rule) -- context.files
    late = Map.take(context.late, Enum.map(new_tags, &Join.callee_name(&1.target)))
    files = Enum.uniq(others ++ for({_callee, {file, _name}} <- late, do: file))
    new_tags = Join.at_every_arity(new_tags)
    {outlines, stale} = Calls.outlines(app.root, files, app.calls_dir)
    {recorded, unreadable} = Join.calling(outlines, new_tags)
    stale = unread(stale, unreadable)

    unrecorded =
      for {file, reason} <- stale,
          reason != :errors,
          into: MapSet.new(),
          do: file

    current = recorded |> Map.take(others) |> Map.drop(MapSet.to_list(unrecorded))

    unrecorded_others = Enum.filter(others, &(&1 in unrecorded))
    uncompiled = App.uncompiled(app, unrecorded_others, checked(context.pending))

    %{
      sites:
        current
        |> Map.merge(Map.drop(context.records, context.outdated))
        |> sites(context, new_tags),
      waiting: unrecorded_others -- uncompiled,
      uncompiled: uncompiled,
      unsure: context.unsure ++ for({file, :errors} <- stale, file in others, do: file),
      late: for({callee, {file, name}} <- late, file in unrecorded, into: %{}, do: {callee, name})
    }
  end

  # The source paths of the other apps that this run of Mix has compiled and checked.
  defp checked(%{manifests: manifests}) do
    for {path, %{source_paths: source_paths} = manifest} <- manifests,
        source_paths != nil and Manifest.this_vm?(manifest),
        into: %{},
        do: {Path.basename(path, Path.extname(path)), source_paths}
  end
end
