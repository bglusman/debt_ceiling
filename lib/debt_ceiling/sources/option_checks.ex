defmodule DebtCeiling.Sources.OptionChecks do
  @moduledoc false
  # Option checks and descriptions shared by the built-in sources.

  alias DebtCeiling.Files

  @doc false
  # `:ok` when `key` is absent or a non-empty string.
  @spec check_string(keyword(), atom()) :: :ok | {:error, String.t()}
  def check_string(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, value} when is_binary(value) and value != "" -> :ok
      {:ok, value} -> {:error, "#{key} must be a non-empty string, got: #{inspect(value)}"}
    end
  end

  @doc false
  # `:ok` when `exempt_marker:` is absent, a non-empty string, or a regex that matches no empty text.
  @spec check_exempt_marker(keyword()) :: :ok | {:error, String.t()}
  def check_exempt_marker(opts), do: DebtCeiling.Exempt.validate(opts)

  @doc false
  # `:ok` when `allowed_in:` is absent or a list of valid globs.
  @spec check_allowed_in(keyword()) :: :ok | {:error, String.t()}
  def check_allowed_in(opts) do
    globs = Keyword.get(opts, :allowed_in, [])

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

  @doc false
  # The `allowed_in:` globs for `explain/1`.
  @spec describe_allowed_in(keyword()) :: String.t()
  def describe_allowed_in(opts) do
    case Keyword.get(opts, :allowed_in, []) do
      [] -> "(no files)"
      globs -> Enum.join(globs, ", ")
    end
  end
end
