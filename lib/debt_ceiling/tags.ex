defmodule DebtCeiling.Tags do
  @moduledoc """
  Debt tags: the code that is debt, declared in doc metadata or in config.

  A public function or macro is tagged with `@doc debt: [...]`, a module with `@moduledoc debt: [...]`
  (either survives `@doc false` / `@moduledoc false`, given before or after it), and code the project
  cannot edit with `debt_tags: [{Module, opts} | {{Module, :fun, arity}, opts}]` in `.debt_ceiling.exs`.

  Keys: `reason` (required, a string), `instead` (a string naming a module or `Module.fun/arity`;
  a module in `@doc` metadata would create a compile-time dependency), `until` (a `Date`), `strict`
  (a boolean; without it the config's `strict:` decides, `false` by default) and `on_due` (`:warn` or `:fail`; without it the config's `deadlines:`
  decides, `:warn` by default). Unknown keys, a missing `reason` and an `on_due` without `until` are
  reported. A tag read from docs keeps its problems; in config they are errors.

  A call of a tag whose `until` has passed is overdue. That is reported loudly and fails nothing, unless
  `on_due` is `:fail`: then `mix debt_ceiling` fails until no call is left or the date is moved. The date
  is compared with today's in UTC, and the day itself is not overdue. Deadlines are for the tags a project
  writes: a dependency's own `until` is shown when code starts to call it, and never makes a tag overdue.

  A function with default arguments has one tag: calls of any arity it accepts are calls of that one
  function, named at its full arity. A config tag may give any of those arities.

  When the config tags what a doc tag already does, the config's tag is used. A config tag on `Kernel`,
  `Kernel.SpecialForms`, `Module` or one of the compiler's own `:elixir_*` modules is an error: calls
  to them are not recorded (see `DebtCeiling.Tracer`).
  """

  defmodule Tag do
    @moduledoc """
    One debt tag.

    `target` is `{module, name, arity}` for a function or macro and the module for a module tag.
    `arities` are the arities a function accepts, of which `target` has the highest: `1..2` for
    `def f(a, b \\\\ 1)`. It is nil for a module tag, and the arity as written for a config tag, whose
    function has not been looked up.
    `source` says where it was declared; `file` is the source file a doc tag was compiled from (as the
    compiler recorded it) or `".debt_ceiling.exs"` for a config tag, and `line` the line of the `def` or
    `defmodule` (on Elixir 1.17, of the function's first `@doc`; nil for a config tag). `on_due` is nil when
    the tag does not say.

    `problems` lists what is wrong with the tag's keys; a key with a bad value is left at its default.
    `deadline_problems` are those of them that may hide a deadline or what it does: a bad or repeated
    `until` or `on_due`, an `on_due` without `until`, an unknown key (it may be a misspelt one), or a tag that is
    no keyword list.

    `dependency?` is true for a tag in the docs of a dependency, whose deadline does not count here. It is
    set when a project's tags are read together, not by `DebtCeiling.Tags.from_docs/1`.
    """

    @enforce_keys [:target]
    defstruct [
      :target,
      :arities,
      :reason,
      :instead,
      :until,
      :on_due,
      strict: nil,
      source: :doc,
      file: nil,
      line: nil,
      problems: [],
      deadline_problems: [],
      dependency?: false
    ]

    @type target :: {module(), atom(), arity()} | module()

    @type t :: %__MODULE__{
            target: target(),
            arities: Range.t() | nil,
            reason: String.t() | nil,
            instead: String.t() | nil,
            until: Date.t() | nil,
            strict: boolean() | nil,
            on_due: :warn | :fail | nil,
            source: :doc | :moduledoc | :config,
            file: String.t() | nil,
            line: pos_integer() | nil,
            problems: [String.t()],
            deadline_problems: [String.t()],
            dependency?: boolean()
          }
  end

  alias DebtCeiling.{AtomicFile, Calls, ManyFiles}

  @keys [:reason, :instead, :until, :strict, :on_due]
  @defaults [reason: nil, instead: nil, until: nil, strict: nil, on_due: nil]
  @not_keyword "debt tag must be a keyword list"
  @bad_until "until must be a Date"
  @bad_on_due "on_due must be :warn or :fail"
  @no_until "on_due needs an until"
  @deadline_problems [
    @not_keyword,
    @bad_until,
    @bad_on_due,
    @no_until,
    "duplicate key :until",
    "duplicate key :on_due"
  ]
  @config_file ".debt_ceiling.exs"
  @entry_shape "{Module, opts} or {{Module, :fun, arity}, opts}"

  @doc false
  # Whether a new call of the tag's code may fail a compile: the tag's own `strict:` wins over the config's.
  @spec strict?(Tag.t(), boolean()) :: boolean()
  def strict?(%Tag{strict: nil}, config_strict), do: config_strict
  def strict?(%Tag{strict: strict}, _config_strict), do: strict

  @doc """
  Validates a tag's keyword list.

  Returns every key, in the order `reason`, `instead`, `until`, `strict`, `on_due`, with the default
  (nil) in place of a missing or bad value, and the problems found, each naming
  its key. Never raises.
  """
  @spec parse(term()) :: {keyword(), [String.t()]}
  def parse(meta) do
    if is_list(meta) and Keyword.keyword?(meta) do
      keys = Keyword.keys(meta)
      duplicates = Enum.uniq(keys -- Enum.uniq(keys))
      unknown = Enum.uniq(keys) -- @keys

      {normalized, problems} =
        Enum.map_reduce(@keys, [], fn key, problems ->
          case check(key, Keyword.fetch(meta, key)) do
            {:ok, value} -> {{key, value}, problems}
            {:error, problem} -> {{key, @defaults[key]}, [problem | problems]}
          end
        end)

      {normalized,
       Enum.map(duplicates, &"duplicate key #{inspect(&1)}") ++
         Enum.map(unknown, &unknown_key/1) ++
         Enum.reverse(problems) ++ no_until(normalized, keys)}
    else
      {@defaults, [@not_keyword]}
    end
  end

  # A misspelt `until` or `on_due` hides a deadline, which is why a tag with an unknown key is for review.
  defp unknown_key(key),
    do: "unknown key #{inspect(key)} (known: #{Enum.join(@keys, ", ")}); it may hide a deadline"

  defp no_until(normalized, keys),
    do: if(normalized[:on_due] != nil and :until not in keys, do: [@no_until], else: [])

  defp check(:reason, :error), do: {:error, "reason is required"}

  defp check(:reason, {:ok, reason}),
    do: non_blank_string(:reason, reason, "reason must be a string")

  defp check(:instead, :error), do: {:ok, nil}

  defp check(:instead, {:ok, instead}) do
    non_blank_string(
      :instead,
      instead,
      "instead must be a string (a module in @doc metadata creates a compile-time dependency)"
    )
  end

  # A date struct can be written out with any fields, and one of another calendar may not compare.
  defp check(:until, {:ok, %Date{calendar: Calendar.ISO, year: y, month: m, day: d} = date})
       when is_integer(y) and is_integer(m) and is_integer(d) do
    if Calendar.ISO.valid_date?(y, m, d), do: {:ok, date}, else: {:error, @bad_until}
  end

  defp check(:until, {:ok, _}), do: {:error, @bad_until}
  defp check(:strict, {:ok, strict}) when is_boolean(strict), do: {:ok, strict}
  defp check(:strict, {:ok, _}), do: {:error, "strict must be a boolean"}
  defp check(:on_due, {:ok, on_due}) when on_due in [:warn, :fail], do: {:ok, on_due}
  defp check(:on_due, {:ok, _}), do: {:error, @bad_on_due}
  defp check(key, :error), do: {:ok, @defaults[key]}

  defp non_blank_string(key, value, not_string) do
    cond do
      not is_binary(value) -> {:error, not_string}
      String.trim(value) == "" -> {:error, "#{key} must not be blank"}
      true -> {:ok, value}
    end
  end

  defp deadline_problem?("unknown key " <> _key), do: true
  defp deadline_problem?(problem), do: problem in @deadline_problems

  @doc """
  Reads the tags in a compiled module's docs (`Code.fetch_docs/1`).

  `{:error, :no_docs}` when the module was compiled without docs: its tags cannot be read, which is
  not the same as having none.
  """
  @spec from_docs(module()) :: {:ok, [Tag.t()]} | {:error, :no_docs | String.t()}
  def from_docs(module) when is_atom(module) do
    with {:ok, {tags, _optional}} <- read_docs(module, module, inspect(module)), do: {:ok, tags}
  end

  def from_docs(other), do: {:error, "expected a module, got: #{inspect(other)}"}

  defp read_docs(module, location, name) do
    case Code.fetch_docs(location) do
      {:docs_v1, anno, _language, _format, _moduledoc, metadata, docs}
      when is_map(metadata) and is_list(docs) ->
        file = source_path(metadata, location)
        tags = module_tag(module, anno, metadata, file) ++ function_tags(module, docs, file)
        {:ok, {tags, optional(module, docs)}}

      {:error, :chunk_not_found} ->
        {:error, :no_docs}

      {:error, :module_not_found} ->
        {:error, "cannot read the docs of #{name}: not found"}

      {:error, :invalid_beam} ->
        {:error, "cannot read the docs of #{name}: not a valid .beam file"}

      other ->
        {:error, "cannot read the docs of #{name}: unexpected docs chunk #{inspect(other)}"}
    end
  end

  defp source_path(%{source_path: path}, _location), do: path_string(path)

  # Elixir 1.17 leaves the path out of the docs. The beam's compile info has it, unless the module was
  # compiled with `:deterministic`.
  defp source_path(_metadata, location) do
    with beam when is_list(beam) <- beam_path(location),
         {:ok, {_module, [compile_info: info]}} <- :beam_lib.chunks(beam, [:compile_info]) do
      path_string(info[:source])
    else
      _ -> nil
    end
  end

  @doc false
  # Whether the source file that a `.beam` file was compiled from is known and still there.
  @spec source?(Path.t()) :: boolean()
  def source?(beam) do
    file = source_path(%{}, beam)
    file != nil and File.regular?(file)
  end

  defp beam_path(module) when is_atom(module), do: :code.which(module)
  defp beam_path(path), do: String.to_charlist(path)

  defp path_string(path) when is_binary(path) or (is_list(path) and path != []) do
    case :unicode.characters_to_binary(path) do
      file when is_binary(file) -> file
      _ -> nil
    end
  end

  defp path_string(_path), do: nil

  defp module_tag(module, anno, %{debt: meta} = metadata, file),
    do: [tag(module, nil, meta, :moduledoc, file, line(metadata, anno))]

  defp module_tag(_module, _anno, _metadata, _file), do: []

  defp function_tags(module, docs, file) do
    for {name, arity, anno, %{debt: meta} = metadata} <- functions(docs) do
      arities = arities(arity, metadata)
      tag({module, name, arity}, arities, meta, :doc, file, line(metadata, anno))
    end
  end

  # The functions with default arguments, tagged or not, at every arity they accept: a config tag may
  # name any of them.
  defp optional(module, docs) do
    for {name, arity, _anno, metadata} <- functions(docs),
        first..last//_ = arities <- [arities(arity, metadata)],
        first < last,
        accepted <- arities,
        into: %{},
        do: {{module, name, accepted}, arities}
  end

  defp functions(docs) do
    for {{kind, name, arity}, anno, _signature, _doc, metadata} <- docs,
        kind in [:function, :macro] and is_atom(name) and is_integer(arity),
        do: {name, arity, anno, metadata}
  end

  # `def f(a, b \\ 1)` is documented once, at its full arity, with `defaults: 1`.
  defp arities(arity, %{defaults: n}) when is_integer(n) and n in 1..arity//1,
    do: (arity - n)..arity

  defp arities(arity, _metadata), do: arity..arity

  # `source_annos` (new in Elixir 1.18) holds the `def` line; the doc's own anno can be an earlier `@doc`
  # line.
  defp line(%{source_annos: [{line, _column} | _]}, _anno) when is_integer(line) and line > 0,
    do: line

  defp line(_metadata, line) when is_integer(line) and line > 0, do: line
  defp line(_metadata, {line, _column}) when is_integer(line) and line > 0, do: line
  defp line(_metadata, _anno), do: nil

  defp tag(target, arities, meta, source, file, line) do
    {opts, problems} = parse(meta)

    struct!(
      Tag,
      opts ++
        [
          target: target,
          arities: arities,
          source: source,
          file: file,
          line: line,
          problems: problems,
          deadline_problems: Enum.filter(problems, &deadline_problem?/1)
        ]
    )
  end

  @doc """
  Builds the tags declared in config: `[{Module, opts} | {{Module, :fun, arity}, opts}]`.

  Config tags are written by the project, so any problem is an error naming the entry by its index,
  as is a target given twice.
  """
  @spec from_config(term()) :: {:ok, [Tag.t()]} | {:error, String.t()}
  def from_config(entries) do
    if is_list(entries) and not List.improper?(entries) do
      entries
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], %{}}, fn {entry, index}, {:ok, tags, seen} ->
        case config_tag(entry, index, seen) do
          {:ok, tag} -> {:cont, {:ok, [tag | tags], Map.put(seen, tag.target, index)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, tags, _seen} -> {:ok, Enum.reverse(tags)}
        error -> error
      end
    else
      {:error, "debt_tags must be a list of #{@entry_shape}"}
    end
  end

  defp config_tag({target, meta}, index, seen) do
    cond do
      not target?(target) ->
        {:error, "debt_tags[#{index}]: expected #{@entry_shape}, got: #{inspect(target)}"}

      Map.has_key?(seen, target) ->
        {:error,
         "debt_tags[#{index}] (#{describe(target)}): already tagged by debt_tags[#{seen[target]}]"}

      Calls.compiler_module?(module_of(target)) ->
        {:error,
         "debt_tags[#{index}] (#{describe(target)}): calls to #{inspect(module_of(target))} are " <>
           "not recorded, so this tag would never count one"}

      true ->
        arities = with {_module, _name, arity} <- target, do: arity..arity, else: (_ -> nil)

        case tag(target, arities, meta, :config, @config_file, nil) do
          %Tag{problems: []} = tag ->
            {:ok, tag}

          %Tag{problems: problems} ->
            {:error, "debt_tags[#{index}] (#{describe(target)}): #{Enum.join(problems, "; ")}"}
        end
    end
  end

  defp config_tag(entry, index, _seen),
    do: {:error, "debt_tags[#{index}]: expected #{@entry_shape}, got: #{inspect(entry)}"}

  defp target?({module, name, arity}),
    do: module?(module) and is_atom(name) and is_integer(arity) and arity in 0..255

  defp target?(module), do: module?(module)

  defp module?(module), do: is_atom(module) and module not in [nil, true, false]

  defp module_of({module, _name, _arity}), do: module
  defp module_of(module), do: module

  defp describe({module, name, arity}), do: Exception.format_mfa(module, name, arity)
  defp describe(module), do: inspect(module)

  @typedoc false
  @type index :: %{
          tags: %{Tag.target() => Tag.t()},
          optional: %{{module(), atom(), arity()} => Range.t()},
          no_docs: [module()]
        }

  @cache_tag :debt_ceiling_tags
  @cache_version 4
  # The package's own version, fixed when it is compiled: a cache from another version may hold tags
  # of another shape.
  @package_version Mix.Project.config()[:version]

  @doc false
  # For the compiler, what the docs of the given modules say:
  #
  #   * `tags`: their tags, by target;
  #   * `optional`: for each function with default arguments, tagged or not, the arities it accepts, by
  #     each of its arities;
  #   * `no_docs`: the modules compiled without docs.
  #
  # `modules` is a list of `{module, beam_path}`. What each beam's docs say (or its lack of them) is cached in
  # the ETF file at `cache_path`, keyed by the beam's path, size and mtime, so a beam unchanged since
  # the last call is not read again. The cache keeps only the given modules' entries; it is written
  # through a temporary file and a rename, and a cache that cannot be read or written is ignored.
  # mtimes have one-second resolution, so a beam whose mtime is not before the second the cache is
  # written is not cached (it could change again within that second without changing its key).
  #
  # Targets are expected to be unique: when the same target comes twice (the same module given twice),
  # the first tag is kept, with the problem `also declared at <file>:<line>`.
  #
  # An unreadable beam is an error naming it.
  @spec index([{module(), String.t()}], String.t()) :: {:ok, index()} | {:error, String.t()}
  def index(modules, cache_path) do
    if module_list?(modules) do
      loaded = read_cache(cache_path)

      cache =
        case loaded do
          {:ok, entries} -> entries
          :invalid -> %{}
        end

      modules
      |> beam_stats()
      |> entries(cache)
      |> case do
        {:ok, entries} ->
          write_cache(cache_path, entries, loaded)

          {:ok,
           %{
             tags: index_tags(entries),
             optional: index_optional(entries),
             no_docs: no_docs(entries)
           }}

        error ->
          error
      end
    else
      {:error, "modules must be a list of {module, beam path} pairs, got: #{inspect(modules)}"}
    end
  end

  defp module_list?(modules) do
    is_list(modules) and not List.improper?(modules) and
      Enum.all?(modules, &match?({module, beam} when is_atom(module) and is_binary(beam), &1))
  end

  defp beam_stats(modules) do
    {names, beams} = Enum.unzip(modules)

    Enum.zip_with(names, ManyFiles.stats(beams), fn
      module, {beam, {:ok, %File.Stat{size: size, mtime: mtime}}} ->
        {module, {beam, size, mtime}}

      _module, {beam, {:error, reason}} ->
        {:error, "cannot read #{beam}: #{:file.format_error(reason)}"}
    end)
  end

  # An entry for each module, in order, or the first error. The cache stays in this process.
  defp entries(stats, cache) do
    read =
      stats
      |> Enum.reject(fn {_module, key} -> is_map_key(cache, key) end)
      |> ManyFiles.map(fn
        {:error, message} = error when is_binary(message) ->
          error

        {module, {beam, _size, _mtime} = key} ->
          case read_docs(module, beam, beam) do
            {:ok, found} -> {key, found}
            {:error, :no_docs} = no_docs -> {key, no_docs}
            {:error, _message} = error -> error
          end
      end)

    case List.keyfind(read, :error, 0) do
      nil ->
        found = Map.new(read)
        {:ok, for({module, key} <- stats, do: {module, key, cache[key] || found[key]})}

      error ->
        error
    end
  end

  # Targets are expected to be unique. When two tags share one (a module given twice), the first is
  # kept and names the other in its problems, for the compiler to report.
  defp index_tags(entries) do
    for {_module, _key, {tags, _optional}} when is_list(tags) <- entries,
        tag <- tags,
        reduce: %{} do
      index ->
        case Map.fetch(index, tag.target) do
          {:ok, kept} ->
            problem = "also declared at #{location(tag)}"
            %{index | tag.target => %{kept | problems: kept.problems ++ [problem]}}

          :error ->
            Map.put(index, tag.target, tag)
        end
    end
  end

  defp index_optional(entries) do
    for {_module, _key, {tags, optional}} when is_list(tags) <- entries,
        {function, arities} <- optional,
        into: %{},
        do: {function, arities}
  end

  defp location(%Tag{file: nil}), do: "an unknown file"
  defp location(%Tag{file: file, line: nil}), do: file
  defp location(%Tag{file: file, line: line}), do: "#{file}:#{line}"

  defp no_docs(entries),
    do: Enum.uniq(for({module, _key, {:error, :no_docs}} <- entries, do: module))

  # Not `:safe`: tags hold the project's and its dependencies' module and function atoms, which a
  # fresh VM has not loaded. The cache is written only by this package under `_build/`, so it is
  # trusted as `.beam` files there are; its shape is still checked, and anything else is ignored.
  defp read_cache(path) do
    with {:ok, binary} <- File.read(path),
         {@cache_tag, @cache_version, @package_version, entries} when is_map(entries) <-
           decode(binary),
         true <- Enum.all?(entries, &cache_entry?/1) do
      {:ok, entries}
    else
      _ -> :invalid
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :corrupt
  end

  defp cache_entry?({{beam, size, mtime}, value})
       when is_binary(beam) and is_integer(size) and is_integer(mtime) do
    case value do
      {:error, :no_docs} ->
        true

      {tags, optional} when is_list(tags) and is_map(optional) ->
        keys = Enum.sort(Map.keys(%Tag{target: nil}))
        Enum.all?(tags, &(match?(%Tag{}, &1) and Enum.sort(Map.keys(&1)) == keys))

      _ ->
        false
    end
  end

  defp cache_entry?(_entry), do: false

  # Written through `AtomicFile`. A cache that cannot be written is not an error: the next call reads
  # the beams again. Nothing is written when the file was valid and already holds the entries to keep.
  defp write_cache(path, entries, loaded) do
    cutoff = System.os_time(:second)

    cached =
      for {_module, {_beam, _size, mtime} = key, value} <- entries, mtime < cutoff, into: %{} do
        {key, value}
      end

    if loaded != {:ok, cached} do
      binary = :erlang.term_to_binary({@cache_tag, @cache_version, @package_version, cached})

      with :ok <- File.mkdir_p(Path.dirname(path)) do
        _ = AtomicFile.write(path, binary)
      end
    end

    :ok
  end
end
