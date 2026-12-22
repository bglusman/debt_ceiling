defmodule DebtCeiling.Compiler.Check do
  @moduledoc false
  # One run of the `:debt_ceiling` compiler for an app: joins the app's call records with the debt tags
  # and compares the call sites with the baseline.
  #
  # Every run judges all of the app's files, not only those just compiled: a tag added in another app
  # makes calls debt in files that did not change.

  alias DebtCeiling.{Baseline, Calls, Config, Join, Rule, Tags}
  alias DebtCeiling.Compiler.{App, Manifest, Message, Messages, NewCalls, PrivateTags}

  @type result :: %{
          messages: [Message.t()],
          known: non_neg_integer(),
          failed: non_neg_integer(),
          compiled?: boolean(),
          files: %{String.t() => Manifest.file()}
        }

  # The debt rule's source, by name: a config without such a rule gets the default name.
  @source DebtCeiling.Sources.DebtTags
  @default_rule :debt_calls

  # How long to wait for records still being written: `@attempts` times `@pause` ms.
  @attempts 15
  @pause 20

  @doc false
  # `known` is the number of known call sites in files just compiled, `failed` that of the new calls
  # that fail the compile (only with `warnings_as_errors?`), and `files` the manifest's next entries.
  @spec run(App.t(), Config.t(), Manifest.t(), boolean()) :: result()
  def run(%App{} = app, %Config{} = config, %Manifest{} = manifest, warnings_as_errors?) do
    {rule, tier} = rule(config)
    files = App.files(app, config, rule)
    stale = await_records(app, files)
    records = Calls.read_files(app.calls_dir, files)
    if deleted?(app, manifest), do: Calls.prune(app.root, app.calls_dir)

    context = %{
      app: app,
      config: config,
      rule: rule,
      named: %{name: rule.name, tier: tier},
      files: files,
      records: records,
      missing: for({file, :missing} <- stale, do: file),
      compiled: compiled(records, manifest),
      fail?: fn tag -> warnings_as_errors? and (tag.strict or config.warnings == :compiler) end
    }

    result = %{
      messages: [],
      known: 0,
      failed: 0,
      compiled?: context.compiled != MapSet.new(),
      files: manifest_files(app, records, manifest, context.compiled)
    }

    case read_tags(context) do
      {:ok, doc_tags, tag_messages} ->
        judged = judge(context, Join.tags(doc_tags, config.debt_tags))

        messages =
          unrecorded(stale) ++ tag_messages ++ private_tags(result.files) ++ judged.messages

        %{result | messages: messages, known: judged.known, failed: judged.failed}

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

  # The parallel compiler may count a file as done just before the tracer writes its record.
  defp await_records(app, files, attempts \\ @attempts) do
    stale = Calls.stale(app.root, files, app.calls_dir)
    missing = for {file, :missing} <- stale, do: file

    if missing == [] or attempts == 0 do
      stale
    else
      Process.sleep(@pause)

      Enum.reject(stale, &match?({_file, :missing}, &1)) ++
        await_records(app, missing, attempts - 1)
    end
  end

  # A file with a module that failed to compile, in a compile that succeeded, rescued the failure: its
  # record is all there is.
  defp unrecorded(stale) do
    case for {file, reason} <- stale, reason != :incomplete, do: file do
      [] -> []
      files -> [Messages.unrecorded(Enum.sort(files))]
    end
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

  # The doc tags of the app's modules and of the dependencies' modules it calls, with the messages
  # about them. Modules of the project (the app and the umbrella apps it calls) without docs are an
  # error: their tags would read as none, and their calls as zero.
  defp read_tags(%{app: app} = context) do
    own = App.modules(app)
    deps = App.dep_modules(app, callee_modules(context.records) -- Enum.map(own, &elem(&1, 0)))
    beams = own ++ Enum.map(deps, fn {module, beam, _dep} -> {module, beam} end)

    with {:ok, tags, no_docs} <- Tags.index(beams, app.tags_cache),
         [] <- no_docs(app, own, deps, MapSet.new(no_docs)) do
      {:ok, tags, tag_problems(app, tags, own)}
    else
      {:error, message} -> {:error, [Messages.problem(message)]}
      messages -> {:error, messages}
    end
  end

  defp callee_modules(records) do
    for {_file, %{calls: calls}} <- records, %{callee: callee} <- calls, uniq: true do
      elem(callee, 0)
    end
  end

  defp no_docs(app, own, deps, no_docs) do
    own = for {module, _beam} <- own, elixir?(module), do: module
    own_missing = Enum.filter(own, &(&1 in no_docs))
    siblings = App.siblings(app)

    sibling_messages =
      deps
      |> Enum.filter(fn {module, _beam, dep} ->
        dep in siblings and module in no_docs and elixir?(module)
      end)
      |> Enum.group_by(&elem(&1, 2), &elem(&1, 0))
      |> Enum.map(fn {dep, modules} -> Messages.no_docs(dep, modules) end)

    case own_missing do
      [] -> sibling_messages
      ^own -> [Messages.no_docs(app.name, :all) | sibling_messages]
      modules -> [Messages.no_docs(app.name, modules) | sibling_messages]
    end
  end

  # An Erlang module may have no docs whatever the options.
  defp elixir?(module), do: String.starts_with?(Atom.to_string(module), "Elixir.")

  # A function with default arguments has a tag for each arity; it is reported once.
  defp tag_problems(app, tags, own) do
    own = MapSet.new(own, &elem(&1, 0))

    for({_target, %{problems: [_ | _]} = tag} <- tags, module(tag.target) in own, do: tag)
    |> Enum.sort_by(&{&1.file, &1.line, &1.target}, :desc)
    |> Enum.uniq_by(&{&1.file, &1.line, name(&1.target)})
    |> Enum.reverse()
    |> Enum.map(&Messages.tag_problems(&1, app.root))
  end

  defp module({module, _fun, _arity}), do: module
  defp module(module), do: module

  defp name({module, fun, _arity}), do: {module, fun}
  defp name(module), do: module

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
        %{messages: [message], known: 0, failed: 0}
    end
  end

  defp judge(%{named: named} = context, tags, committed) do
    %{new: new, known: known, unset: unset} =
      context.records
      |> call_sites(context, tags)
      |> NewCalls.judge(committed, &totals(&1, context, tags, committed))

    # A call that only moved never fails a compile.
    new = Enum.map(new, &{&1, NewCalls.rise?(&1) and context.fail?.(&1.tag)})

    unset_messages =
      unset
      |> Enum.group_by(& &1.callee_tag)
      |> Enum.sort_by(fn {tag, _sites} -> Join.callee_name(tag.target) end)
      |> Enum.map(fn {tag, sites} -> Messages.unset(tag, sites, named, context.app.name) end)

    %{
      messages:
        unset_messages ++
          Enum.map(new, fn {new, fails?} -> Messages.new_call(new, named, fails?) end),
      known: Enum.count(known, &(&1.file in context.compiled)),
      failed: Enum.sum(for {%{sites: sites}, true} <- new, do: length(sites))
    }
  end

  defp call_sites(records, %{rule: rule}, tags),
    do:
      Join.call_sites(
        Map.values(records),
        tags,
        Keyword.take(rule.opts, [:count_macro_generated])
      )

  # The whole project's totals. Other apps' files are read only here, when this app has a new call.
  # One that changed since its record was written is about to be compiled again; its calls are left out,
  # so that a call moved out of it to this app is not taken for a rise.
  defp totals(callees, %{app: app, config: config, rule: rule} = context, tags, committed) do
    others = App.source_files(config, rule) -- context.files
    stale = Map.new(Calls.stale(app.root, others, app.calls_dir))
    current = Enum.reject(others, &(stale[&1] in [:missing, :outdated]))
    missing = for {file, :missing} <- stale, do: file

    app.calls_dir
    |> Calls.read_files(current)
    |> Map.merge(context.records)
    |> call_sites(context, tags)
    |> then(&NewCalls.totals(callees, &1, committed, missing ++ context.missing))
  end
end
