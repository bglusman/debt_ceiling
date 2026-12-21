defmodule DebtCeiling.Config do
  @moduledoc """
  Loads and validates `.debt_ceiling.exs`.

  A rule from a pack can be overridden by giving a rule of the same name, or disabled by setting it to
  `false` (`rules: [some_rule: false]`).
  """

  alias DebtCeiling.{Files, Packs, Rule}

  @file_name ".debt_ceiling.exs"
  @top_keys [:paths, :exclude, :packs, :warnings, :rules, :debt_tags, :deadlines]
  @rule_keys [:source, :policy, :tier, :paths, :exclude, :message]
  @policies [:ceiling, :ledger, :signal]
  @tiers [:hard, :reviewed, :advisory]

  defstruct [
    :root,
    paths: [],
    exclude: [],
    packs: [],
    warnings: :diagnostics,
    rules: [],
    debt_tags: [],
    raw: []
  ]

  @type t :: %__MODULE__{
          root: String.t(),
          paths: [String.t()],
          exclude: [String.t()],
          packs: [atom()],
          warnings: :diagnostics | :compiler,
          rules: [Rule.t()],
          debt_tags: list(),
          raw: keyword()
        }

  @doc "Loads `.debt_ceiling.exs` from `root`."
  @spec load(String.t()) :: {:ok, t()} | {:error, :not_found} | {:error, String.t()}
  def load(root) do
    path = Path.join(root, @file_name)

    if File.regular?(path) do
      with {:ok, keyword} <- eval(path), do: from_keyword(keyword, root)
    else
      {:error, :not_found}
    end
  end

  @doc "Validates a config keyword list and builds the config."
  @spec from_keyword(term(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def from_keyword(keyword, root) do
    with :ok <- check_keyword(keyword, "config"),
         :ok <- check_keys(keyword, @top_keys, "config"),
         {:ok, paths} <- string_list(keyword, :paths, default_paths(root)),
         {:ok, exclude} <- string_list(keyword, :exclude, []),
         :ok <- validate_globs(exclude, "config"),
         {:ok, packs} <- atom_list(keyword, :packs),
         {:ok, warnings} <- warnings(keyword),
         {:ok, rule_specs} <- rule_specs(keyword, packs),
         {:ok, rules} <- build_rules(rule_specs) do
      {:ok,
       %__MODULE__{
         root: root,
         paths: paths,
         exclude: exclude,
         packs: packs,
         warnings: warnings,
         rules: rules,
         debt_tags: Keyword.get(keyword, :debt_tags, []),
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

  @doc """
  Evaluates config text that came from `file` and checks that it returns a list.

  `file` is given to the compiler (for stack traces and diagnostics); errors name its base name. An
  exception, a throw or an exit in the text is an error, not a crash.
  """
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

  defp check_keys(keyword, known, what) do
    case Keyword.keys(keyword) -- known do
      [] ->
        :ok

      unknown ->
        {:error,
         "unknown key #{Enum.map_join(Enum.uniq(unknown), ", ", &inspect/1)} in #{what}; " <>
           "known keys: #{Enum.map_join(known, ", ", &inspect/1)}"}
    end
  end

  defp default_paths(root) do
    apps =
      case File.ls(Path.join(root, "apps")) do
        {:ok, entries} ->
          entries
          |> Enum.sort()
          |> Enum.map(&"apps/#{&1}/lib")
          |> Enum.filter(&File.dir?(Path.join(root, &1)))

        {:error, _} ->
          []
      end

    if apps == [], do: ["lib"], else: apps
  end

  defp string_list(keyword, key, default) do
    case Keyword.get(keyword, key, default) do
      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, "#{inspect(key)} must be a list of strings"}

      _ ->
        {:error, "#{inspect(key)} must be a list of strings"}
    end
  end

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

  defp validate_globs(entries, what) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case Files.validate_glob(entry) do
        :ok -> {:cont, :ok}
        {:error, message} -> {:halt, {:error, "#{what}: exclude #{message}"}}
      end
    end)
  end

  defp warnings(keyword) do
    case Keyword.get(keyword, :warnings, :diagnostics) do
      w when w in [:diagnostics, :compiler] -> {:ok, w}
      other -> {:error, "warnings must be :diagnostics or :compiler, got: #{inspect(other)}"}
    end
  end

  # Pack rules come first; a user rule of the same name replaces one, and `name: false` disables it.
  defp rule_specs(keyword, packs) do
    with {:ok, pack_rules} <- pack_rules(packs),
         user = Keyword.get(keyword, :rules, []),
         :ok <- check_keyword(user, "rules") do
      merged =
        Enum.reduce(user, pack_rules, fn {name, spec}, acc ->
          List.keystore(acc, name, 0, {name, spec})
        end)

      {:ok, Enum.reject(merged, fn {_name, spec} -> spec == false end)}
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

    with :ok <- check_keyword(spec, what),
         {:ok, source} <- resolve_source(name, spec),
         known = @rule_keys ++ source_option_keys(source),
         :ok <- check_keys(spec, known, what),
         {:ok, policy} <- policy(name, source, spec),
         {:ok, tier} <- tier(name, policy, spec),
         {:ok, paths} <- optional_string_list(name, spec, :paths, nil),
         {:ok, exclude} <- optional_string_list(name, spec, :exclude, []),
         :ok <- validate_globs(exclude, what),
         {:ok, opts} <-
           validate_opts(name, source, raw_opts) do
      {:ok,
       Rule.new(
         name: name,
         source: source,
         policy: policy,
         tier: tier,
         paths: paths,
         exclude: exclude,
         opts: opts,
         digest_opts: raw_opts
       )}
    end
  end

  defp resolve_source(name, spec) do
    source =
      case Keyword.fetch(spec, :source) do
        {:ok, s} -> s
        :error -> if Keyword.has_key?(spec, :pattern), do: :pattern, else: nil
      end

    module =
      case source do
        :pattern -> {:ok, DebtCeiling.Sources.Pattern}
        :regex -> {:ok, DebtCeiling.Sources.Regex}
        nil -> {:error, "rule #{inspect(name)} has no source (set source: or pattern:)"}
        mod when is_atom(mod) -> {:ok, mod}
        other -> {:error, "rule #{inspect(name)} has an invalid source: #{inspect(other)}"}
      end

    with {:ok, mod} <- module do
      if Code.ensure_loaded?(mod),
        do: {:ok, mod},
        else: {:error, "rule #{inspect(name)}: source module #{inspect(mod)} is not available"}
    end
  end

  defp source_option_keys(source) do
    if function_exported?(source, :option_keys, 0), do: source.option_keys(), else: []
  end

  defp policy(name, source, spec) do
    default = if function_exported?(source, :default_policy, 0), do: source.default_policy()

    case Keyword.get(spec, :policy, default) do
      p when p in @policies ->
        {:ok, p}

      nil ->
        {:error, "rule #{inspect(name)} needs a policy: the source has no default"}

      other ->
        {:error,
         "rule #{inspect(name)}: policy must be one of #{inspect(@policies)}, got: #{inspect(other)}"}
    end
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
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, "rule #{inspect(name)}: #{inspect(key)} must be a list of strings"}

      _ ->
        {:error, "rule #{inspect(name)}: #{inspect(key)} must be a list of strings"}
    end
  end

  defp validate_opts(name, source, opts) do
    if function_exported?(source, :validate_opts, 1) do
      case source.validate_opts(opts) do
        {:ok, validated} when is_list(validated) ->
          {:ok, validated}

        {:error, message} when is_binary(message) ->
          {:error, "rule #{inspect(name)}: #{message}"}

        other ->
          {:error,
           "rule #{inspect(name)}: #{inspect(source)}.validate_opts/1 returned #{inspect(other)}; " <>
             "expected {:ok, opts} or {:error, message}"}
      end
    else
      {:ok, opts}
    end
  end
end
