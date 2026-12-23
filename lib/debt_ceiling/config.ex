defmodule DebtCeiling.Config do
  @moduledoc """
  Loads and validates `.debt_ceiling.exs`. Its `raw` field (the file's keyword list as evaluated) is
  internal and may change.

  `paths:` lists the directories (searched recursively) and single files the rules read; a rule's own
  `paths:` replace them (`paths: []` selects nothing). `exclude:` entries of the config and of a rule
  are combined: an entry without glob characters (`*?[{`) is a directory prefix, anything else a glob
  matched against the path relative to the project root. Paths and excludes are normalized (`./lib`,
  `lib/` and `lib//` are `lib`); dot files and dot directories are skipped when walking a directory.

  Paths and excludes are relative to the project root: an absolute one, or one with a `..` segment,
  is a config error.

  `default_paths?` is true when the config gives no `paths:` (so `paths` holds the defaults: `lib`, or
  `<apps_path>/*/lib` in an umbrella, `apps` unless `mix.exs` says another directory). A path the config
  or a rule names that does not exist fails the rule when it runs; so does a project none of whose
  default paths exists (an umbrella app without a `lib` beside others that have one is fine).

  A rule from a pack can be overridden by giving a rule of the same name, or disabled by setting it to
  `false` (`rules: [some_rule: false]`). A name may appear once in `rules:`, and is made of ASCII
  letters, digits, `_`, `.` and `-`, not starting with `.` or `-` (it names the baseline file); two
  names may not differ only in case.

  Every rule takes `message:`, what to do about a violation: it is printed under a rule that rose (or,
  for a ledger, has new findings), and pattern and regex rules also give it to each finding in place
  of their default text.

  Ledger rules also take `scope:` (`:all`, the default, or `:changed`) and `count_changed:` (a
  boolean), and ceiling rules `group_by:` (a key column index: each value of that column gets its own
  ceiling), whatever their source; other policies refuse them. `group_by:` is experimental: its
  behaviour may change before 1.0.

  `debt_tags:` tags code the project cannot edit, `[{Module, opts} | {{Module, :fun, arity}, opts}]`,
  with the keys of `@doc debt:` (see `DebtCeiling.Tags`); any problem with an entry is a config error,
  and `debt_tags` holds the built `DebtCeiling.Tags.Tag`s. `strict: true` (default `false`) makes every
  tag strict, which lets a new call of its code fail a compile that makes warnings errors; a tag's own
  `strict:` wins. `deadlines: [on_due: :warn | :fail]` (default
  `:warn`) is what a tag whose `until:` date has passed does when the tag does not say: `:fail` fails
  `mix debt_ceiling` while the tag has calls.
  """

  alias DebtCeiling.{Files, Packs, Rule, Tags}
  alias DebtCeiling.Sources.OptionChecks
  alias DebtCeiling.Calls.Paths
  alias DebtCeiling.Install.MixExs

  @file_name ".debt_ceiling.exs"
  @default_apps_dir "apps"
  @top_keys [:paths, :exclude, :packs, :strict, :rules, :debt_tags, :deadlines]
  @rule_keys [:source, :policy, :tier, :paths, :exclude, :message]
  @policies [:ceiling, :ledger, :signal]

  # The sources of this package, by the short name a config may use.
  @builtin_sources %{
    pattern: DebtCeiling.Sources.Pattern,
    regex: DebtCeiling.Sources.Regex,
    debt_tags: DebtCeiling.Sources.DebtTags
  }
  # Options a policy reads from the rule, accepted whatever the source declares.
  @policy_keys %{
    ceiling: [:group_by, :allow_rise],
    ledger: [:scope, :count_changed],
    signal: []
  }
  @all_policy_keys @policy_keys |> Map.values() |> Enum.concat()
  # A rule name becomes a file name under `.debt_ceiling/` and a git pathspec.
  @rule_name ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/
  @tiers [:hard, :reviewed, :advisory]

  defstruct [
    :root,
    paths: [],
    default_paths?: true,
    exclude: [],
    packs: [],
    strict: false,
    rules: [],
    debt_tags: [],
    deadlines: [on_due: :warn],
    raw: []
  ]

  @type t :: %__MODULE__{
          root: String.t(),
          paths: [String.t()],
          default_paths?: boolean(),
          exclude: [String.t()],
          packs: [atom()],
          strict: boolean(),
          rules: [Rule.t()],
          debt_tags: [Tags.Tag.t()],
          deadlines: [on_due: :warn | :fail],
          raw: keyword()
        }

  @doc """
  Loads `.debt_ceiling.exs` from `root`.

  The compiler passes an internal option that leaves out a rule whose source module cannot be loaded
  (the module may be in an app that is not compiled yet).
  """
  @spec load(String.t(), keyword()) :: {:ok, t()} | {:error, :not_found} | {:error, String.t()}
  def load(root, opts \\ []) do
    path = Path.join(root, @file_name)

    if File.regular?(path) do
      with {:ok, keyword} <- eval(path), do: from_keyword(keyword, root, opts)
    else
      {:error, :not_found}
    end
  end

  @doc false
  @spec from_keyword(term(), String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def from_keyword(keyword, root, opts \\ []) do
    with :ok <- check_keyword(keyword, "config"),
         :ok <- check_duplicate_keys(keyword, "config"),
         :ok <- check_keys(keyword, @top_keys, "config"),
         {:ok, paths} <- paths(keyword, root),
         :ok <- check_inside(paths, :paths, "config"),
         {:ok, exclude} <- string_list(keyword, :exclude, []),
         :ok <- check_inside(exclude, :exclude, "config"),
         :ok <- validate_globs(exclude, "config"),
         {:ok, packs} <- atom_list(keyword, :packs),
         {:ok, strict} <- strict(keyword),
         {:ok, rule_specs} <- rule_specs(keyword, packs),
         {:ok, rules} <- rule_specs |> available(opts) |> build_rules(),
         {:ok, debt_tags} <- Tags.from_config(Keyword.get(keyword, :debt_tags, [])),
         {:ok, deadlines} <- deadlines(keyword) do
      {:ok,
       %__MODULE__{
         root: root,
         paths: paths,
         default_paths?: not Keyword.has_key?(keyword, :paths),
         exclude: exclude,
         packs: packs,
         strict: strict,
         rules: rules,
         debt_tags: debt_tags,
         deadlines: deadlines,
         raw: keyword
       }}
    end
  end

  defp eval(path) do
    case File.read(path) do
      {:ok, text} -> eval_string(text, path)
      {:error, reason} -> {:error, "cannot read #{@file_name}: #{:file.format_error(reason)}"}
    end
  end

  # Evaluates config text that came from `file` and checks that it returns a list. `file` is given to
  # the compiler (for stack traces and diagnostics); errors name its base name. An exception, a throw
  # or an exit in the text is an error, not a crash.
  @doc false
  @spec eval_string(String.t(), String.t()) :: {:ok, list()} | {:error, String.t()}
  def eval_string(text, file) do
    name = Path.basename(file)

    try do
      case Code.eval_string(text, [], file: file) do
        {keyword, _binding} when is_list(keyword) ->
          {:ok, keyword}

        {other, _binding} ->
          {:error, "#{name} must return a keyword list, got: #{inspect(other)}"}
      end
    rescue
      e -> {:error, "#{name} failed to load: #{Exception.message(e)}"}
    catch
      kind, value -> {:error, "#{name} failed to load: #{Exception.format_banner(kind, value)}"}
    end
  end

  defp check_keyword(value, what) do
    if is_list(value) and Keyword.keyword?(value),
      do: :ok,
      else: {:error, "#{what} must be a keyword list, got: #{inspect(value)}"}
  end

  # A repeated key would be read once (the first) and reported as unknown on the next check.
  defp check_duplicate_keys(keyword, what) do
    keys = Keyword.keys(keyword)

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [key | _] -> {:error, "duplicate key #{inspect(key)} in #{what}"}
    end
  end

  defp check_keys(keyword, known, what) do
    case Enum.uniq(Keyword.keys(keyword)) -- known do
      [] ->
        :ok

      unknown ->
        {:error,
         "unknown key #{Enum.map_join(Enum.uniq(unknown), ", ", &inspect/1)} in #{what}; " <>
           "known keys: #{Enum.map_join(known, ", ", &inspect/1)}"}
    end
  end

  # Without `paths:`, where the rules read by default.
  defp paths(keyword, root) do
    if Keyword.has_key?(keyword, :paths),
      do: string_list(keyword, :paths, []),
      else: default_paths(root)
  end

  defp default_paths(root) do
    with {:ok, layout} <- apps_dir(root), do: default_paths(layout, &disk_dirs(root, &1))
  end

  @doc false
  @spec default_apps_dir() :: String.t()
  def default_apps_dir, do: @default_apps_dir

  @doc false
  # The default paths. A project known not to be an umbrella (`:plain`) has `lib`, whatever `apps/` holds.
  # For an umbrella (or a tree with no `mix.exs` to say, `{:guess, dir}`): the `lib` of each app in its
  # apps directory that has one, or `lib`. `dirs` says which directories a directory has, as paths from
  # the root, sorted: `{:ok, [path]}`, or an error that ends it. The base side gives it git's tree,
  # HEAD's the disk.
  @spec default_paths(layout(), (String.t() -> {:ok, [String.t()]} | {:error, String.t()})) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def default_paths(:plain, _dirs), do: {:ok, ["lib"]}

  def default_paths({_kind, apps_dir}, dirs) do
    with {:ok, apps} <- dirs.(apps_dir),
         {:ok, libs} <- app_libs(apps, dirs) do
      {:ok, if(libs == [], do: ["lib"], else: libs)}
    end
  end

  defp app_libs(apps, dirs) do
    Enum.reduce_while(apps, {:ok, []}, fn app, {:ok, libs} ->
      lib = Path.join(app, "lib")

      case dirs.(app) do
        {:ok, found} -> {:cont, {:ok, if(lib in found, do: libs ++ [lib], else: libs)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp disk_dirs(root, path) do
    case File.ls(Path.join(root, path)) do
      {:ok, names} ->
        dirs =
          for name <- Enum.sort(names),
              File.dir?(Path.join([root, path, name])),
              do: Path.join(path, name)

        {:ok, dirs}

      {:error, _} ->
        {:ok, []}
    end
  end

  @computed_apps_path "mix.exs sets apps_path: to something other than a string, so where the apps are " <>
                        "is not known: set paths: in .debt_ceiling.exs"

  @typedoc """
  What the project is: `:plain`, an umbrella with its apps directory, or `{:guess, dir}` where there is no
  `mix.exs` to say (the default directory is tried).
  """
  @type layout :: :plain | {:umbrella | :guess, String.t()}

  @doc false
  # The layout of the project at `root`, as Mix has it when it is running that project, else as the text
  # of its `mix.exs` has it (a child app of an umbrella, running, knows its parent's directory too).
  @spec apps_dir(String.t()) :: {:ok, layout()} | {:error, String.t()}
  def apps_dir(root) do
    case mix_apps_path(root) do
      {:ok, dir} ->
        {:ok, {:umbrella, Files.normalize(dir)}}

      :none ->
        {:ok, :plain}

      :text ->
        case File.read(Path.join(root, "mix.exs")) do
          {:ok, text} -> text |> apps_dir_of() |> from_child(root)
          {:error, _} -> {:ok, {:guess, @default_apps_dir}}
        end
    end
  end

  # A computed `apps_path:` in the umbrella's own `mix.exs` is not known from its text, but a child app
  # that is being compiled is in the apps directory.
  defp from_child({:error, @computed_apps_path} = error, root) do
    with true <- Paths.mix_project?(),
         file when is_binary(file) <- Mix.Project.project_file(),
         parent = file |> Path.expand() |> Path.dirname() |> Path.dirname(),
         true <- Path.dirname(parent) == Path.expand(root) do
      {:ok, {:umbrella, Path.basename(parent)}}
    else
      _ -> error
    end
  end

  defp from_child(other, _root), do: other

  @doc false
  # The same from the text of a `mix.exs`, for one that is not on the disk (the base side's). Text that
  # is not Elixir cannot be judged.
  @spec apps_dir_of(String.t()) :: {:ok, layout()} | {:error, String.t()}
  def apps_dir_of(text) do
    with {:ok, _ast} <- parse(text) do
      case MixExs.apps_path(text) do
        {:ok, dir} -> {:ok, {:umbrella, Files.normalize(dir)}}
        :none -> {:ok, :plain}
        :unknown -> {:error, @computed_apps_path}
      end
    end
  end

  defp parse(text) do
    case Code.string_to_quoted(text) do
      {:ok, ast} ->
        {:ok, ast}

      {:error, _} ->
        {:error,
         "mix.exs cannot be read, so where the apps are is not known: set paths: in .debt_ceiling.exs"}
    end
  end

  # Mix knows `apps_path:` also when it is computed, if the project it is running is this one.
  defp mix_apps_path(root) do
    with true <- Paths.mix_project?(),
         file when is_binary(file) <- Mix.Project.project_file(),
         true <- Path.expand(file) == Path.join(Path.expand(root), "mix.exs") do
      case Mix.Project.config()[:apps_path] do
        dir when is_binary(dir) -> {:ok, dir}
        _ -> :none
      end
    else
      _ -> :text
    end
  end

  defp string_list(keyword, key, default) do
    case Keyword.get(keyword, key, default) do
      nil when key == :exclude ->
        {:ok, []}

      list when is_list(list) ->
        if Enum.all?(list, &text?/1),
          do: {:ok, list},
          else: {:error, "#{inspect(key)} must be a list of strings"}

      _ ->
        {:error, "#{inspect(key)} must be a list of strings"}
    end
  end

  # A path or a glob is text that is shown in output and written to files: not any bytes.
  defp text?(value), do: is_binary(value) and String.valid?(value)

  defp atom_list(keyword, key) do
    case Keyword.get(keyword, key, []) do
      list when is_list(list) ->
        if Enum.all?(list, &is_atom/1),
          do: {:ok, list},
          else: {:error, "#{inspect(key)} must be a list of atoms"}

      _ ->
        {:error, "#{inspect(key)} must be a list of atoms"}
    end
  end

  # Paths and excludes are relative to the project root and stay under it: a finding, a baseline row
  # and a report name files relative to the root.
  defp check_inside(entries, key, what) do
    Enum.find_value(entries, :ok, fn entry ->
      cond do
        String.starts_with?(entry, "/") ->
          {:error,
           "#{what}: #{key}: #{inspect(entry)} is absolute; paths are relative to the project root"}

        ".." in String.split(entry, "/") ->
          {:error,
           "#{what}: #{key}: #{inspect(entry)} has a .. segment; paths stay inside the project root"}

        true ->
          nil
      end
    end)
  end

  defp validate_globs(entries, what) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case Files.validate_glob(entry) do
        :ok -> {:cont, :ok}
        {:error, message} -> {:halt, {:error, "#{what}: exclude #{message}"}}
      end
    end)
  end

  defp strict(keyword) do
    case Keyword.get(keyword, :strict, false) do
      strict when is_boolean(strict) -> {:ok, strict}
      other -> {:error, "strict must be true or false, got: #{inspect(other)}"}
    end
  end

  defp deadlines(keyword) do
    deadlines = Keyword.get(keyword, :deadlines, [])

    with :ok <- check_keyword(deadlines, "deadlines"),
         :ok <- check_duplicate_keys(deadlines, "deadlines"),
         :ok <- check_keys(deadlines, [:on_due], "deadlines") do
      case Keyword.get(deadlines, :on_due, :warn) do
        on_due when on_due in [:warn, :fail] ->
          {:ok, [on_due: on_due]}

        other ->
          {:error, "deadlines: on_due must be :warn or :fail, got: #{inspect(other)}"}
      end
    end
  end

  # Pack rules come first; a user rule of the same name replaces one, and `name: false` disables it.
  defp rule_specs(keyword, packs) do
    with {:ok, pack_rules} <- pack_rules(packs),
         user = Keyword.get(keyword, :rules, []),
         :ok <- check_keyword(user, "rules"),
         :ok <- check_unique(user) do
      merged =
        Enum.reduce(user, pack_rules, fn {name, spec}, acc ->
          List.keystore(acc, name, 0, {name, spec})
        end)

      enabled = Enum.reject(merged, fn {_name, spec} -> spec == false end)
      with :ok <- check_case_unique(enabled), do: {:ok, enabled}
    end
  end

  # A rule's name is its baseline's file name, and macOS and Windows file systems ignore case.
  defp check_case_unique(specs) do
    specs
    |> Enum.map(&elem(&1, 0))
    |> Enum.group_by(&String.downcase(Atom.to_string(&1)))
    |> Enum.find_value(:ok, fn
      {_lower, [first, second | _]} ->
        {:error,
         "rules #{inspect(first)} and #{inspect(second)} differ only in case; their baseline " <>
           "files would be the same file on a case-insensitive file system"}

      _ ->
        nil
    end)
  end

  defp check_unique(rules) do
    case Keyword.keys(rules) -- Enum.uniq(Keyword.keys(rules)) do
      [] -> :ok
      [name | _] -> {:error, "rule #{inspect(name)} is defined more than once in rules"}
    end
  end

  defp pack_rules(packs) do
    Enum.reduce_while(packs, {:ok, []}, fn pack, {:ok, acc} ->
      case Packs.rules(pack) do
        {:ok, rules} ->
          {:cont, {:ok, Enum.reduce(rules, acc, &List.keystore(&2, elem(&1, 0), 0, &1))}}

        :error ->
          known = Enum.map_join(Packs.names(), ", ", &inspect/1)

          {:halt,
           {:error,
            "unknown pack #{inspect(pack)}; known packs: #{if known == "", do: "(none)", else: known}"}}
      end
    end)
  end

  defp available(specs, opts) do
    if Keyword.get(opts, :skip_unavailable_sources, false) do
      Enum.reject(specs, fn {name, spec} ->
        with true <- Keyword.keyword?(spec),
             {:ok, module} <- source_module(name, spec) do
          not Code.ensure_loaded?(module)
        else
          _ -> false
        end
      end)
    else
      specs
    end
  end

  defp build_rules(specs) do
    Enum.reduce_while(specs, {:ok, []}, fn {name, spec}, {:ok, acc} ->
      case build_rule(name, spec) do
        {:ok, rule} -> {:cont, {:ok, [rule | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rules} -> {:ok, Enum.reverse(rules)}
      error -> error
    end
  end

  defp build_rule(name, spec) do
    what = "rule #{inspect(name)}"

    raw_opts =
      if Keyword.keyword?(spec),
        do: Keyword.drop(spec, [:source, :policy, :tier, :paths, :exclude])

    with :ok <- check_name(name),
         :ok <- check_keyword(spec, what),
         :ok <- check_duplicate_keys(spec, what),
         {:ok, source} <- resolve_source(name, spec),
         {:ok, source_keys} <- source_option_keys(name, source),
         :ok <- check_needs_and_version(name, source),
         {:ok, file_keys} <- file_keys(name, source, source_keys),
         {:ok, policy} <- policy(name, source, spec),
         :ok <- check_rule_keys(spec, name, policy, source_keys ++ file_keys),
         {:ok, tier} <- tier(name, policy, spec),
         :ok <- check_allow_rise(name, tier, spec),
         {:ok, paths} <- optional_string_list(name, spec, :paths, nil),
         :ok <- check_inside(paths || [], :paths, what),
         {:ok, exclude} <- optional_string_list(name, spec, :exclude, []),
         exclude = exclude || [],
         :ok <- check_inside(exclude, :exclude, what),
         :ok <- validate_globs(exclude, what),
         # Policy options the source does not declare are the policy's alone: checked here, kept out
         # of the source's validate_opts/1 and added back to the rule's opts for the policy to read.
         {policy_opts, source_opts} =
           Keyword.split(raw_opts, @policy_keys[policy] -- source_keys),
         :ok <- validate_policy_opts(name, policy_opts),
         # Likewise the keys the runner applies for a source that reads files.
         {file_opts, source_opts} = Keyword.split(source_opts, file_keys),
         :ok <- validate_file_opts(name, file_opts),
         {:ok, opts} <- validate_opts(name, source, source_opts) do
      {:ok,
       Rule.new(
         name: name,
         source: source,
         policy: policy,
         tier: tier,
         paths: paths,
         exclude: exclude,
         allowed_in: Keyword.get(file_opts, :allowed_in, []),
         exempt_marker: file_opts[:exempt_marker],
         opts: opts ++ policy_opts ++ file_opts,
         digest_opts: raw_opts
       )}
    end
  end

  defp check_name(name) do
    if Regex.match?(@rule_name, Atom.to_string(name)),
      do: :ok,
      else:
        {:error,
         "rule #{inspect(name)}: a rule name is made of ASCII letters, digits, _, . and -, " <>
           "and does not start with . or -"}
  end

  # Unknown keys are an error naming the known ones; a policy option on another policy's rule says so.
  defp check_rule_keys(spec, name, policy, source_keys) do
    known = @rule_keys ++ source_keys ++ @policy_keys[policy]

    case Enum.find(Enum.uniq(Keyword.keys(spec)) -- known, &(&1 in @all_policy_keys)) do
      nil ->
        check_keys(spec, known, "rule #{inspect(name)}")

      :allow_rise ->
        {:error,
         "rule #{inspect(name)}: allow_rise applies to ceiling rules only; a #{policy} rule has no " <>
           "ceiling, so there is no rise to allow"}

      key ->
        owner = Enum.find_value(@policy_keys, fn {p, keys} -> if key in keys, do: p end)

        {:error,
         "rule #{inspect(name)}: #{key} applies to #{owner} rules only; " <>
           "this rule's policy is #{inspect(policy)}"}
    end
  end

  # The keys the runner applies for a rule whose source reads files (`DebtCeiling.Runner.FileKeys`): not
  # one that needs the project compiled, such as debt tags, nor one that takes the key itself.
  defp file_keys(name, source, source_keys) do
    with {:ok, needs} <- callback(name, source, {:needs, 0}, []) do
      if needs == :compiled,
        do: {:ok, []},
        else: {:ok, DebtCeiling.Runner.FileKeys.keys() -- source_keys}
    end
  end

  defp validate_file_opts(name, opts) do
    checks = [
      fn -> OptionChecks.check_allowed_in(opts) end,
      fn -> OptionChecks.check_string(opts, :exempt_marker) end
    ]

    Enum.find_value(checks, :ok, fn check ->
      case check.() do
        :ok -> nil
        {:error, message} -> {:error, "rule #{inspect(name)}: #{message}"}
      end
    end)
  end

  defp validate_policy_opts(name, opts) do
    Enum.find_value(opts, :ok, fn
      {:scope, scope} when scope in [:all, :changed] ->
        nil

      {:scope, other} ->
        {:error, "rule #{inspect(name)}: scope must be :all or :changed, got: #{inspect(other)}"}

      {:count_changed, flag} when is_boolean(flag) ->
        nil

      {:count_changed, other} ->
        {:error, "rule #{inspect(name)}: count_changed must be a boolean, got: #{inspect(other)}"}

      {:allow_rise, _} ->
        # Needs the tier, so `check_allow_rise/3` has it.
        nil

      {:group_by, column} when is_integer(column) and column >= 0 ->
        nil

      {:group_by, other} ->
        {:error,
         "rule #{inspect(name)}: group_by must be a non-negative integer (a key column index), " <>
           "got: #{inspect(other)}"}
    end)
  end

  # `allow_rise: [to: 24, reason: "..."]` lets a rise of a hard ceiling rule against the base branch through
  # as a review, up to a total of `to`. A rule whose rise is never refused has nothing to allow.
  defp check_allow_rise(name, tier, spec) do
    case Keyword.fetch(spec, :allow_rise) do
      :error ->
        :ok

      {:ok, _allow} when tier != :hard ->
        {:error,
         "rule #{inspect(name)}: allow_rise is for hard rules only: a rise of a #{inspect(tier)} rule " <>
           "is never refused, so there is nothing to allow"}

      {:ok, allow} ->
        check_allowance(name, allow)
    end
  end

  defp check_allowance(name, allow) do
    what = "rule #{inspect(name)} allow_rise"

    if Keyword.keyword?(allow) and allow != [] do
      with :ok <- check_duplicate_keys(allow, what),
           :ok <- check_keys(allow, [:to, :reason], what),
           :ok <- required_key(name, allow, :to),
           :ok <- required_key(name, allow, :reason) do
        allowance_values(name, allow)
      end
    else
      if allow == [],
        do: {:error, "rule #{inspect(name)}: allow_rise needs reason: and to:, missing to:"},
        else:
          {:error,
           "rule #{inspect(name)}: allow_rise must be a keyword list with to: and reason:, " <>
             "got: #{inspect(allow)}"}
    end
  end

  defp required_key(name, allow, key) do
    if Keyword.has_key?(allow, key),
      do: :ok,
      else: {:error, "rule #{inspect(name)}: allow_rise needs reason: and to:, missing #{key}:"}
  end

  defp allowance_values(name, allow) do
    to = Keyword.fetch!(allow, :to)
    reason = Keyword.fetch!(allow, :reason)

    cond do
      not (is_integer(to) and to > 0) ->
        {:error,
         "rule #{inspect(name)}: allow_rise to: must be a positive integer, got: #{inspect(to)}"}

      not (is_binary(reason) and String.trim(reason) != "") ->
        {:error,
         "rule #{inspect(name)}: allow_rise reason: must be a non-blank string, got: " <>
           inspect(reason)}

      true ->
        :ok
    end
  end

  defp inferred_source(spec) do
    cond do
      Keyword.has_key?(spec, :pattern) -> :pattern
      Keyword.has_key?(spec, :regex) -> :regex
      true -> nil
    end
  end

  # A lower-case atom such as :regexp is a mistyped built-in name, not a module.
  defp custom_source(name, mod) do
    if String.starts_with?(Atom.to_string(mod), "Elixir.") do
      {:ok, mod}
    else
      {:error,
       "rule #{inspect(name)}: unknown source #{inspect(mod)}; built in: :pattern, :regex, " <>
         ":debt_tags; or a module that implements DebtCeiling.Source"}
    end
  end

  defp resolve_source(name, spec) do
    with {:ok, mod} <- source_module(name, spec) do
      cond do
        not Code.ensure_loaded?(mod) ->
          {:error, "rule #{inspect(name)}: source module #{inspect(mod)} is not available"}

        not function_exported?(mod, :findings, 2) ->
          {:error,
           "rule #{inspect(name)}: #{inspect(mod)} is not a source: it does not implement " <>
             "DebtCeiling.Source (it has no findings/2)"}

        true ->
          {:ok, mod}
      end
    end
  end

  defp source_module(name, spec) do
    source =
      case Keyword.fetch(spec, :source) do
        {:ok, s} -> s
        :error -> inferred_source(spec)
      end

    case source do
      nil -> {:error, "rule #{inspect(name)} has no source (set source:, pattern: or regex:)"}
      mod when is_map_key(@builtin_sources, mod) -> {:ok, Map.fetch!(@builtin_sources, mod)}
      mod when is_atom(mod) -> custom_source(name, mod)
      other -> {:error, "rule #{inspect(name)} has an invalid source: #{inspect(other)}"}
    end
  end

  @doc false
  # Whether `source` names one of this package's sources, by its short name or its module.
  @spec builtin_source?(term()) :: boolean()
  def builtin_source?(source),
    do: Map.has_key?(@builtin_sources, source) or source in Map.values(@builtin_sources)

  @doc false
  # The modules the rules of the config at `root` name as their sources, other than this package's,
  # by evaluating the config; `:error` when it cannot be evaluated.
  @spec own_source_modules(String.t()) :: {:ok, [module()]} | :error
  def own_source_modules(root) do
    path = Path.join(root, @file_name)

    with {:ok, text} <- File.read(path),
         {:ok, keyword} <- eval_string(text, path),
         true <- Keyword.keyword?(keyword) do
      rules = Keyword.get(keyword, :rules, [])
      rules = if Keyword.keyword?(rules), do: rules, else: []

      modules =
        for {_name, spec} <- rules,
            Keyword.keyword?(spec),
            source = Keyword.get(spec, :source),
            is_atom(source) and source != nil and not builtin_source?(source),
            do: source

      {:ok, Enum.uniq(modules)}
    else
      _ -> :error
    end
  end

  # A source's callback that raises, throws or exits is an error naming the rule and the callback, not a
  # crash of whatever loads the config (the compiler included).
  defp callback(name, source, {fun, arity} = callback, args) do
    if function_exported?(source, fun, arity) do
      {:ok, apply(source, fun, args)}
    else
      {:ok, :undefined}
    end
  rescue
    e ->
      {:error,
       "rule #{inspect(name)}: #{callback_name(source, callback)} raised: #{Exception.message(e)}"}
  catch
    kind, value ->
      {:error,
       "rule #{inspect(name)}: #{callback_name(source, callback)} failed: " <>
         Exception.format_banner(kind, value)}
  end

  defp callback_name(source, {fun, arity}), do: "#{inspect(source)}.#{fun}/#{arity}"

  # `needs/0` and `version/0` are read later (when a rule is run, and for the ledger's cache), where a
  # bad one would crash: they are checked once, here.
  defp check_needs_and_version(name, source) do
    with :ok <-
           check_callback(
             name,
             source,
             {:needs, 0},
             &(&1 in [:source, :compiled]),
             "one of [:source, :compiled]"
           ) do
      check_callback(
        name,
        source,
        {:version, 0},
        &(is_integer(&1) and &1 > 0),
        "a positive integer"
      )
    end
  end

  defp check_callback(name, source, callback, valid?, expected) do
    case callback(name, source, callback, []) do
      {:ok, :undefined} ->
        :ok

      {:ok, value} ->
        if valid?.(value),
          do: :ok,
          else:
            {:error,
             "rule #{inspect(name)}: #{callback_name(source, callback)} returned " <>
               "#{inspect(value)}; expected #{expected}"}

      error ->
        error
    end
  end

  defp source_option_keys(name, source) do
    case callback(name, source, {:option_keys, 0}, []) do
      {:ok, :undefined} ->
        {:ok, []}

      {:ok, keys} ->
        if is_list(keys) and not List.improper?(keys) and Enum.all?(keys, &is_atom/1),
          do: {:ok, keys},
          else:
            {:error,
             "rule #{inspect(name)}: #{callback_name(source, {:option_keys, 0})} returned " <>
               "#{inspect(keys)}; expected a list of atoms"}

      error ->
        error
    end
  end

  defp policy(name, source, spec) do
    with {:ok, default} <- default_policy(name, source), do: policy(name, source, spec, default)
  end

  defp default_policy(name, source) do
    case callback(name, source, {:default_policy, 0}, []) do
      {:ok, :undefined} ->
        {:ok, nil}

      {:ok, policy} when policy in @policies ->
        {:ok, policy}

      {:ok, other} ->
        {:error,
         "rule #{inspect(name)}: #{callback_name(source, {:default_policy, 0})} returned " <>
           "#{inspect(other)}; expected one of #{inspect(@policies)}"}

      error ->
        error
    end
  end

  defp policy(name, source, spec, default) do
    case Keyword.get(spec, :policy, default) do
      p when p in @policies ->
        supported_policy(name, source, p)

      nil ->
        {:error,
         "rule #{inspect(name)} needs a policy: the source has no default; set policy: to " <>
           ":ceiling, :ledger or :signal"}

      other ->
        {:error,
         "rule #{inspect(name)}: policy must be one of #{inspect(@policies)}, got: #{inspect(other)}"}
    end
  end

  defp supported_policy(name, source, policy) do
    with {:ok, supported} <- supported_policies(name, source) do
      supported_policy(name, source, policy, supported)
    end
  end

  defp supported_policies(name, source) do
    case callback(name, source, {:policies, 0}, []) do
      {:ok, :undefined} -> {:ok, @policies}
      other -> other
    end
  end

  defp supported_policy(name, source, policy, supported) do
    cond do
      not policies?(supported) ->
        {:error,
         "rule #{inspect(name)}: #{inspect(source)}.policies/0 returned #{inspect(supported)}; " <>
           "expected a non-empty list of #{inspect(@policies)}"}

      policy in supported ->
        {:ok, policy}

      true ->
        {:error,
         "rule #{inspect(name)}: #{inspect(source)} supports only policy " <>
           "#{Enum.map_join(supported, " or ", &inspect/1)}, got: #{inspect(policy)}"}
    end
  end

  defp policies?(term) do
    is_list(term) and term != [] and not List.improper?(term) and
      Enum.all?(term, &(&1 in @policies))
  end

  defp tier(name, policy, spec) do
    default = if policy == :ceiling, do: :hard, else: :advisory

    case Keyword.get(spec, :tier, default) do
      t when t in @tiers ->
        {:ok, t}

      other ->
        {:error,
         "rule #{inspect(name)}: tier must be one of #{inspect(@tiers)}, got: #{inspect(other)}"}
    end
  end

  defp optional_string_list(name, spec, key, default) do
    case Keyword.get(spec, key, default) do
      nil ->
        {:ok, nil}

      list when is_list(list) ->
        if Enum.all?(list, &text?/1),
          do: {:ok, list},
          else: {:error, "rule #{inspect(name)}: #{inspect(key)} must be a list of strings"}

      _ ->
        {:error, "rule #{inspect(name)}: #{inspect(key)} must be a list of strings"}
    end
  end

  defp validate_opts(name, source, opts) do
    case callback(name, source, {:validate_opts, 1}, [opts]) do
      {:ok, :undefined} ->
        {:ok, opts}

      {:ok, {:ok, validated}} when is_list(validated) ->
        {:ok, validated}

      {:ok, {:error, message}} when is_binary(message) ->
        {:error, "rule #{inspect(name)}: #{message}"}

      {:ok, other} ->
        {:error,
         "rule #{inspect(name)}: #{inspect(source)}.validate_opts/1 returned #{inspect(other)}; " <>
           "expected {:ok, opts} or {:error, message}"}

      error ->
        error
    end
  end
end
