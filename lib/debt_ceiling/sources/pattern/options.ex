defmodule DebtCeiling.Sources.Pattern.Options do
  @moduledoc false
  # Validates a pattern rule's options and describes its pattern for the default finding message.
  #
  # See `DebtCeiling.Sources.Pattern` for what each pattern form counts.

  alias DebtCeiling.Sources.OptionChecks

  @forms "{:call, Module, :fun | [:fun] | :any}, {:call, Module, :fun | [:fun] | :any, arity}, " <>
           "{:module, Module}, {:struct, Module}, {:attribute, :name} or {:match, quoted}, " <>
           "where quoted is a call or operator node such as quote(do: Process.put(_, _))"

  @doc """
  Checks `pattern` (required) and `except`, each a valid pattern or a non-empty list of them,
  `allowed_in` (a list of valid globs), `exempt_marker` (a non-empty string or a regex) and `message` (a non-empty string), and returns
  the options unchanged.
  """
  @spec validate(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def validate(opts) do
    with {:ok, pattern} <- fetch_pattern(opts),
         :ok <- check_patterns(:pattern, pattern),
         :ok <- check_except(opts),
         :ok <- OptionChecks.check_allowed_in(opts),
         :ok <- OptionChecks.check_exempt_marker(opts),
         :ok <- OptionChecks.check_string(opts, :message) do
      {:ok, opts}
    end
  end

  @doc """
  A short description of a valid pattern.

      iex> DebtCeiling.Sources.Pattern.Options.describe({:call, Application, [:get_env, :fetch_env]})
      "call to Application.get_env, Application.fetch_env"
  """
  @spec describe(tuple() | [tuple()]) :: String.t()
  def describe(patterns) when is_list(patterns), do: Enum.map_join(patterns, ", or ", &describe/1)
  def describe({:call, mod, names}), do: describe({:call, mod, names, nil})

  def describe({:call, mod, names, arity}) do
    suffix = if arity, do: "/#{arity}", else: ""
    names = if names == :any, do: ["*"], else: List.wrap(names)
    "call to " <> Enum.map_join(names, ", ", &"#{inspect(mod)}.#{&1}#{suffix}")
  end

  def describe({:module, mod}), do: "reference to #{inspect(mod)}"
  def describe({:struct, mod}), do: "use of %#{inspect(mod)}{}"
  def describe({:attribute, name}), do: "use of @#{name}"
  def describe({:match, quoted}), do: "match of #{Macro.to_string(quoted)}"

  defp fetch_pattern(opts) do
    case Keyword.fetch(opts, :pattern) do
      {:ok, pattern} -> {:ok, pattern}
      :error -> {:error, "pattern is required, one of #{@forms}"}
    end
  end

  defp check_except(opts) do
    case Keyword.fetch(opts, :except) do
      :error -> :ok
      {:ok, except} -> check_patterns(:except, except)
    end
  end

  # A pattern, or a non-empty list of them.
  defp check_patterns(key, []),
    do: {:error, "#{key} must not be empty: give a pattern, or a list of at least one"}

  defp check_patterns(key, patterns) when is_list(patterns) do
    Enum.find_value(patterns, :ok, fn pattern ->
      case check_pattern(key, pattern) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp check_patterns(key, pattern), do: check_pattern(key, pattern)

  defp check_pattern(key, pattern) do
    cond do
      valid_pattern?(pattern) ->
        :ok

      match?({:match, _}, pattern) and misplaced_dots?(elem(pattern, 1)) ->
        {:error,
         "#{key} #{inspect(pattern)} is not valid; ... stands for the rest of a list of " <>
           "arguments, so it may only be the last one"}

      true ->
        {:error, "#{key} #{inspect(pattern)} is not valid; expected #{@forms}"}
    end
  end

  defp valid_pattern?({:call, mod, names}), do: atom_name?(mod) and names?(names)

  defp valid_pattern?({:call, mod, names, arity}),
    do: atom_name?(mod) and names?(names) and is_integer(arity) and arity >= 0

  defp valid_pattern?({kind, name}) when kind in [:module, :struct, :attribute],
    do: atom_name?(name)

  # The top level must be a node with a line to report: a call or operator, not a literal, a
  # two-element tuple or a lone variable (which would match everything).
  defp valid_pattern?({:match, {_form, meta, args} = quoted})
       when is_list(meta) and is_list(args),
       do: Macro.validate(quoted) == :ok and not misplaced_dots?(quoted)

  defp valid_pattern?(_other), do: false

  # `...` stands for the rest of a list of arguments, so only as its last element.
  defp misplaced_dots?({:..., _, []}), do: true

  defp misplaced_dots?({form, _, args}) when is_list(args),
    do: misplaced_dots?(form) or misplaced_dots?(args)

  defp misplaced_dots?(list) when is_list(list) and list != [] do
    case Enum.split(list, -1) do
      {init, [{:..., _, []}]} -> Enum.any?(init, &misplaced_dots?/1)
      _ -> Enum.any?(list, &misplaced_dots?/1)
    end
  end

  defp misplaced_dots?({left, right}), do: misplaced_dots?(left) or misplaced_dots?(right)
  defp misplaced_dots?(_other), do: false

  # An atom that can name a module, function or attribute: not nil or a boolean.
  defp atom_name?(atom), do: is_atom(atom) and atom not in [nil, true, false]

  defp names?([_ | _] = names), do: Enum.all?(names, &atom_name?/1)
  defp names?(name), do: atom_name?(name)
end
