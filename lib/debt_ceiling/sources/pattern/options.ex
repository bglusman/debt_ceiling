defmodule DebtCeiling.Sources.Pattern.Options do
  @moduledoc """
  Validates a pattern rule's options and describes its pattern for the default finding message.

  See `DebtCeiling.Sources.Pattern` for what each pattern form counts.
  """

  alias DebtCeiling.Files

  @forms "{:call, Module, :fun | [:fun] | :any}, {:call, Module, :fun | [:fun] | :any, arity}, " <>
           "{:module, Module}, {:struct, Module}, {:attribute, :name} or {:match, quoted}, " <>
           "where quoted is a call or operator node such as quote(do: Process.put(_, _))"

  @doc """
  Checks `pattern` (required), `allowed_in` (a list of valid globs), `exempt_marker` and `message`
  (non-empty strings), and returns the options unchanged.
  """
  @spec validate(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def validate(opts) do
    with {:ok, pattern} <- fetch_pattern(opts),
         :ok <- check_pattern(pattern),
         :ok <- check_allowed_in(Keyword.get(opts, :allowed_in, [])),
         :ok <- check_string(opts, :exempt_marker),
         :ok <- check_string(opts, :message) do
      {:ok, opts}
    end
  end

  @doc """
  A short description of a valid pattern.

      iex> DebtCeiling.Sources.Pattern.Options.describe({:call, Application, [:get_env, :fetch_env]})
      "call to Application.get_env, Application.fetch_env"
  """
  @spec describe(tuple()) :: String.t()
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

  defp check_pattern(pattern) do
    if valid_pattern?(pattern),
      do: :ok,
      else: {:error, "pattern #{inspect(pattern)} is not valid; expected #{@forms}"}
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
       do: Macro.validate(quoted) == :ok

  defp valid_pattern?(_other), do: false

  # An atom that can name a module, function or attribute: not nil or a boolean.
  defp atom_name?(atom), do: is_atom(atom) and atom not in [nil, true, false]

  defp names?([_ | _] = names), do: Enum.all?(names, &atom_name?/1)
  defp names?(name), do: atom_name?(name)

  defp check_allowed_in(globs) do
    if is_list(globs) and Enum.all?(globs, &is_binary/1) do
      Enum.find_value(globs, :ok, fn glob ->
        case Files.validate_glob(glob) do
          :ok -> nil
          {:error, message} -> {:error, "allowed_in: #{message}"}
        end
      end)
    else
      {:error, "allowed_in must be a list of strings, got: #{inspect(globs)}"}
    end
  end

  defp check_string(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, value} when is_binary(value) and value != "" -> :ok
      {:ok, value} -> {:error, "#{key} must be a non-empty string, got: #{inspect(value)}"}
    end
  end
end
