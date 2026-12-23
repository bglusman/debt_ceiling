defmodule Mix.Tasks.DebtCeiling.Install.Docs do
  @moduledoc false
  # Shared by the task's two definitions, compiled with and without Igniter.

  @doc false
  @spec shortdoc() :: String.t()
  def shortdoc, do: "Sets up debt_ceiling in a project"

  @doc false
  @spec moduledoc() :: String.t()
  def moduledoc do
    """
    Sets up debt_ceiling in a project. It is run by

        mix igniter.install debt_ceiling

    which adds the dependency first. It needs [Igniter](https://hexdocs.pm/igniter): install its archive with
    `mix archive.install hex igniter_new`, or add
    `{:igniter, "~> 0.6 and >= 0.6.11", only: [:dev, :test]}` to the project's dependencies.

    A dependency that is there already keeps its `only:`. With `--yes`, that needs a committed `mix.exs`, as
    Igniter replaces the dependency first; an `only:` that calls a function or reads an attribute is left
    as it is.

    It shows the changes and asks before it writes them:

      * `.debt_ceiling.exs`, with a few rules to start from, unless there is one. One counts the calls of
        code tagged as debt, from the first `@doc debt: [reason: "..."]` you write. It is commented out,
        with the reason, where it would fail: with `docs: false` (or a `docs:` that is computed), or if
        the next step has to be done by hand;
      * the `:debt_ceiling` compiler and the `DebtCeiling.Tracer` tracer in `mix.exs`, next to those
        there are, only in the environments the dependency is installed in. In an umbrella it adds them
        to each app's `mix.exs`, with the dependency. Where it cannot edit a `mix.exs` safely, it leaves the
        file alone and prints what to add;
      * `.github/workflows/debt_ceiling.yml`, which checks pull requests and pushes to `main` or
        `master`, if the project has a `.github` directory and no such file. It runs in the environment
        a plain `mix debt_ceiling` does, unless the dependency is not installed in `:dev`: then it sets
        `MIX_ENV` to one that has it.

    Then it runs `mix debt_ceiling`, which writes today's counts to `.debt_ceiling/`. If the dependency is
    not installed in the environment this runs in (`only: :test`), it says what to run instead. Commit all of
    it.
    Run again, it changes nothing that is there.

    In an umbrella, run it at the umbrella's root.

    ## Options

      * `--ci` - write the workflow also without a `.github` directory
      * `--no-ci` - do not write the workflow
      * `--dry-run` - show the changes and write nothing
      * `--yes` - do not ask
    """
  end

  @doc false
  @spec needs_igniter!() :: no_return()
  def needs_igniter! do
    DebtCeiling.CLI.fail!("""
    mix debt_ceiling.install needs Igniter. Install its archive and let it do the rest:

        mix archive.install hex igniter_new
        mix igniter.install debt_ceiling

    If Igniter is in your project already, debt_ceiling was compiled before it was added:

        mix deps.compile debt_ceiling --force

    To set debt_ceiling up by hand, see https://hexdocs.pm/debt_ceiling.\
    """)
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.DebtCeiling.Install do
    @shortdoc __MODULE__.Docs.shortdoc()
    @moduledoc __MODULE__.Docs.moduledoc()

    use Igniter.Mix.Task

    alias DebtCeiling.{Files, Git}
    alias DebtCeiling.Install.{MixExs, Versions}

    @envs [:dev, :test]
    @config ".debt_ceiling.exs"
    @baselines ".debt_ceiling"
    @workflow ".github/workflows/debt_ceiling.yml"

    # `mix igniter.install` can remove Igniter from the project when it is done.
    @doc false
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    # `dep_opts` and not `only`, which Igniter (0.9.0 too) would write first: a list as a dependency's
    # first option gets no brackets, and `mix.exs` does not parse.
    @impl Igniter.Mix.Task
    def info(argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :debt_ceiling,
        example: "mix igniter.install debt_ceiling",
        dep_opts: dep_opts(argv, Mix.Project.config()[:deps] || [], committed_mix_exs()),
        schema: [ci: :boolean]
      }
    end

    @doc false
    # The options to give the dependency: not those it has already in `deps`, nor `only:` when the user
    # said `--only`. With `--yes`, Igniter has by now replaced a dependency that was there by one without
    # options, so its environments are read from the committed `mix.exs`: narrower ones could break a
    # build that uses another.
    @spec dep_opts([String.t()], [tuple()], String.t()) :: keyword()
    def dep_opts(argv, deps, committed) do
      only? = Enum.any?(argv, &(&1 == "--only" or String.starts_with?(&1, "--only=")))
      given = if only?, do: [:only], else: []
      dep = found(MixExs.dep(committed))
      only = if dep, do: dep.envs, else: @envs
      Keyword.drop([runtime: false, only: only], given ++ own_options(deps))
    end

    defp committed_mix_exs do
      case Git.show(File.cwd!(), "HEAD", "mix.exs") do
        {:ok, text} -> text
        _ -> ""
      end
    end

    defp own_options(deps) do
      case List.keyfind(deps, :debt_ceiling, 0) do
        {_name, _requirement, options} -> Keyword.keys(options)
        {_name, [_ | _] = options} -> Keyword.keys(options)
        _ -> []
      end
    end

    # Until it is compiled again (see above), this is still here when Igniter is not.
    @impl Mix.Task
    def run(argv) do
      if Code.ensure_loaded?(Igniter.Mix.Task),
        do: super(argv),
        else: __MODULE__.Docs.needs_igniter!()
    end

    @impl Igniter.Mix.Task
    def supports_umbrella?, do: true

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      {igniter, root} = read(igniter, "mix.exs")

      if MixExs.umbrella_app?(root) do
        Igniter.add_issue(
          igniter,
          "This is an app of an umbrella. Run `mix igniter.install debt_ceiling` at the umbrella's root: " <>
            "its apps share one #{@config}."
        )
      else
        install(igniter, root)
      end
    end

    defp install(igniter, root) do
      {igniter, apps} = apps(igniter, root)
      dep = Enum.find_value([root | Map.values(apps)], &found(MixExs.dep(&1)))
      envs = if dep, do: dep.envs, else: @envs

      env = check_env(envs)
      {igniter, no_tags} = mix_files(igniter, root, apps, dep, envs)

      igniter
      |> config(root, no_tags, env, envs)
      |> workflow(igniter.args.options[:ci], env)
      |> commit_notice()
    end

    # The environment to set for the package's tasks, on the user's machine and in CI alike: a rule on debt
    # tags counts what the environment compiles. Nil for that of a plain `mix debt_ceiling`, which is
    # Mix's choice, wherever it has the dependency.
    defp check_env(envs) do
      cond do
        :dev in envs -> nil
        :test in envs -> :test
        true -> hd(envs)
      end
    end

    defp mix(nil), do: "mix"
    defp mix(env), do: "MIX_ENV=#{env} mix"

    defp found({:ok, dep}), do: dep
    defp found(:none), do: nil

    # The `mix.exs` of each of an umbrella's apps, by path.
    defp apps(igniter, root) do
      case MixExs.apps_path(root) do
        {:ok, dir} ->
          {igniter, paths} = find(igniter, Path.join(dir, "*/mix.exs"))
          {igniter, Map.new(paths, &{&1, igniter |> read(&1) |> elem(1)})}

        _ ->
          {igniter, %{}}
      end
    end

    # The baselines are written by a `mix` of its own, after the files are: it runs the rules just written.
    # `no_tags` says why the rule on debt tags would fail, or (`{:may, reason}`) may: it is commented out
    # then, as a check that fails from the start is of no use for the other rules either.
    defp config(igniter, root, no_tags, env, envs) do
      if Igniter.exists?(igniter, @config) do
        Igniter.add_notice(
          igniter,
          "Kept your #{@config}. `#{mix(env)} debt_ceiling` writes any baseline that is missing."
        )
      else
        {igniter, applications} = applications(igniter, root)
        {fails, until} = no_tags_until(no_tags, env || :dev)
        no_tags = for reason <- no_tags, do: with({:may, reason} <- reason, do: reason)

        igniter
        |> Igniter.copy_template(template("debt_ceiling.exs.eex"), @config,
          applications: applications,
          no_tags: no_tags,
          no_tags_fails: fails,
          no_tags_until: until,
          mix: mix(env)
        )
        |> count(env, envs)
        |> no_tags_notice(no_tags, fails, until)
      end
    end

    defp no_tags_until(no_tags, env) do
      if Enum.all?(no_tags, &match?({:may, _reason}, &1)),
        do: {"may fail", "if docs are on in #{inspect(env)}, where the check runs"},
        else: {"would fail", "when this is solved"}
    end

    # Igniter runs a task in the environment it was started in, which may not have the dependency.
    defp count(igniter, env, envs) do
      if Mix.env() in envs and env in [nil, Mix.env()] do
        Igniter.add_task(igniter, "debt_ceiling")
      else
        Igniter.add_notice(
          igniter,
          "Now run `#{mix(env || :dev)} debt_ceiling`, which writes today's counts to #{@baselines}/. " <>
            "This ran in #{inspect(Mix.env())}, and the check runs in #{inspect(env || :dev)}."
        )
      end
    end

    defp no_tags_notice(igniter, [], _fails, _until), do: igniter

    defp no_tags_notice(igniter, reasons, fails, until) do
      Igniter.add_notice(
        igniter,
        "The rule `debt_calls`, on code tagged as debt, is commented out in #{@config}, as it " <>
          "#{fails}: #{Enum.join(reasons, "; ")}. Take the `#` off #{until}."
      )
    end

    # The files that start an application, where Phoenix's generator reads its config.
    defp applications(igniter, root) do
      glob =
        case MixExs.apps_path(root) do
          {:ok, dir} -> Path.join(dir, "*/lib/*/application.ex")
          _ -> "lib/*/application.ex"
        end

      find(igniter, glob)
    end

    defp find(igniter, glob) do
      igniter = Igniter.include_glob(igniter, glob)
      match? = Files.glob_matcher([glob])
      paths = for %{path: path} <- Rewrite.sources(igniter.rewrite), match?.(path), do: path
      {igniter, Enum.sort(paths)}
    end

    defp template(name), do: Application.app_dir(:debt_ceiling, ["priv", "install", name])

    # Adds the compiler and the tracer, and says why debt tags cannot be counted, if they cannot.
    defp mix_files(igniter, root, apps, _dep, envs) when apps == %{} do
      case MixExs.apps_path(root) do
        :none -> wire(igniter, "mix.exs", root, envs, nil)
        # An umbrella's root compiles nothing.
        {:ok, _dir} -> {igniter, []}
        :unknown -> no_app_changed(igniter, "`apps_path:`")
      end
    end

    defp mix_files(igniter, _root, _apps, nil, _envs),
      do: no_app_changed(igniter, "the dependency `:debt_ceiling`")

    # Mix compiles each app with only its own dependencies loaded, so each needs this one. The apps are in
    # one directory, so an app's own path to it is right in the others.
    defp mix_files(igniter, root, apps, dep, envs) do
      apps
      |> Enum.sort()
      |> Enum.reduce({igniter, []}, fn {path, text}, {igniter, no_tags} ->
        up = length(Path.split(path)) - 1
        dep = found(MixExs.dep(root, up: up)) || dep
        own = found(MixExs.dep(text))
        own_envs = if own, do: own.envs, else: envs
        {igniter, reasons} = wire(igniter, path, text, own_envs, dep.source)
        {igniter, no_tags ++ reasons ++ not_checked(path, own_envs, check_env(envs) || :dev)}
      end)
    end

    defp not_checked(path, envs, env) do
      if env in envs do
        []
      else
        has = Enum.map_join(envs, " and ", &inspect/1)
        ["#{path} has debt_ceiling in #{has}, but the check runs in #{inspect(env)}"]
      end
    end

    defp no_app_changed(igniter, unread) do
      {Igniter.add_warning(igniter, """
       No app's mix.exs was changed: #{unread} is not written out in the umbrella's. To count and warn
       about new calls of code tagged as debt, see `mix help compile.debt_ceiling`.
       """), ["no app's mix.exs has the compiler and the tracer"]}
    end

    defp wire(igniter, path, text, envs, dep) do
      case MixExs.wire(text, envs: envs, dep: dep) do
        {:ok, ^text} ->
          {igniter, no_docs(path, text)}

        {:ok, new} ->
          {Igniter.update_elixir_file(igniter, path, fn _zipper ->
             {:ok, new |> Sourceror.parse_string!() |> Sourceror.Zipper.zip()}
           end), no_docs(path, text)}

        {:manual, snippet} ->
          # An umbrella's app would have got the dependency too.
          not_added =
            if dep,
              do: "Nothing was added to #{path}",
              else:
                "The :debt_ceiling compiler and the DebtCeiling.Tracer tracer were not added to #{path}"

          {Igniter.add_warning(igniter, """
           #{not_added}: it computes a value that would have to be edited. To count and warn about new
           calls of code tagged as debt, add this to it, next to the entries it has:

           #{snippet}
           """), ["#{path} lacks the compiler and the tracer" | no_docs(path, text)]}
      end
    end

    defp no_docs(path, text) do
      case MixExs.docs(text) do
        true -> []
        false -> ["#{path} has `docs: false`, and tags are read from the docs"]
        :computed -> [{:may, "#{path} computes `docs:`, and tags are read from the docs"}]
      end
    end

    defp workflow(igniter, false, _env), do: igniter

    defp workflow(igniter, ci, env) do
      check =
        "`#{mix(env)} debt_ceiling --check --base \"origin/<base branch>\"` for each pull request, in " <>
          "the environment you run `mix debt_ceiling` in"

      cond do
        Igniter.exists?(igniter, @workflow) ->
          Igniter.add_notice(igniter, "Kept your #{@workflow}.")

        dir = subdirectory() ->
          Igniter.add_notice(
            igniter,
            "No CI workflow was written: GitHub reads them at the repository's root, and this project is in " <>
              "#{dir}. There, run #{check}."
          )

        ci || Igniter.exists?(igniter, ".github") ->
          write_workflow(igniter, env)

        true ->
          Igniter.add_notice(
            igniter,
            "No CI workflow was written: there is no .github directory (`--ci` writes one anyway). Have " <>
              "your CI run #{check}, with the base branch's history fetched."
          )
      end
    end

    # The project's directory in its git repository, when that is not the repository's root.
    defp subdirectory do
      case Git.prefix(File.cwd!()) do
        {:ok, ""} -> nil
        {:ok, prefix} -> prefix
        {:error, _} -> nil
      end
    end

    defp write_workflow(igniter, env) do
      igniter = Igniter.include_glob(igniter, ".github/workflows/*.{yml,yaml}")

      workflows =
        for %{path: path} <- Rewrite.sources(igniter.rewrite),
            Path.dirname(path) == Path.dirname(@workflow),
            do: path

      paths = Versions.version_files() ++ Enum.sort(workflows)
      files = for path <- paths, {_, text} = read(igniter, path), text, do: {path, text}
      assigns = files |> Versions.find() |> Map.put(:mix_env, env) |> Map.to_list()
      Igniter.copy_template(igniter, template("workflow.yml.eex"), @workflow, assigns)
    end

    defp read(igniter, path) do
      igniter = Igniter.include_existing_file(igniter, path)

      case Rewrite.source(igniter.rewrite, path) do
        {:ok, source} -> {igniter, Rewrite.Source.get(source, :content)}
        {:error, _} -> {igniter, nil}
      end
    end

    defp commit_notice(igniter) do
      changed =
        for source <- Rewrite.sources(igniter.rewrite),
            Rewrite.Source.from?(source, :string) or Igniter.changed?(source),
            do: source.path

      if changed == [] do
        igniter
      else
        # The dependency's own two files, which `mix igniter.install` wrote before this task ran.
        baselines = if @config in changed, do: [@baselines <> "/"], else: []
        files = Enum.uniq(["mix.exs", "mix.lock"] ++ baselines ++ Enum.sort(changed))
        # `count/2` may have left a step before it.
        now = if baselines != [] and igniter.tasks == [], do: "Then", else: "Now"
        Igniter.add_notice(igniter, "#{now} commit #{Enum.join(files, ", ")}.")
      end
    end
  end
else
  defmodule Mix.Tasks.DebtCeiling.Install do
    @shortdoc "#{__MODULE__.Docs.shortdoc()} (needs Igniter)"
    @moduledoc __MODULE__.Docs.moduledoc()

    use Mix.Task

    # Igniter may be added to the project later.
    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)

    @impl Mix.Task
    def run(_args), do: __MODULE__.Docs.needs_igniter!()
  end
end
