defmodule DebtCeiling.TestSource do
  @moduledoc false
  @behaviour DebtCeiling.Source

  @impl true
  def id, do: :test_source
  @impl true
  def findings(_context, _opts), do: {:ok, []}
  @impl true
  def default_policy, do: :ceiling
  @impl true
  def option_keys, do: [:pattern, :flag]

  @impl true
  def validate_opts(opts) do
    case Keyword.fetch(opts, :flag) do
      {:ok, flag} when not is_boolean(flag) -> {:error, "flag must be a boolean"}
      _ -> {:ok, Keyword.put_new(opts, :normalised, true)}
    end
  end
end

defmodule DebtCeiling.TestLedgerSource do
  @moduledoc false
  @behaviour DebtCeiling.Source

  @impl true
  def id, do: :test_ledger_source
  @impl true
  def findings(_context, _opts), do: {:ok, []}
  @impl true
  def default_policy, do: :ledger
end

defmodule DebtCeiling.TestPoliciesSource do
  @moduledoc false
  # Its policies are whatever the test puts in its process.
  @behaviour DebtCeiling.Source

  @impl true
  def id, do: :test_policies_source
  @impl true
  def findings(_context, _opts), do: {:ok, []}
  @impl true
  def default_policy, do: :ceiling
  @impl true
  def policies, do: Process.get(__MODULE__)
end

defmodule DebtCeiling.TestBadSource do
  @moduledoc false
  @behaviour DebtCeiling.Source

  @impl true
  def id, do: :test_bad_source
  @impl true
  def findings(_context, _opts), do: {:ok, []}
  @impl true
  def default_policy, do: :ceiling
  @impl true
  def validate_opts(_opts), do: :oops
end

defmodule DebtCeiling.TestCallbackSource do
  @moduledoc false
  # Each config-time callback does what the test puts in its process for it: `{:return, value}`, `:raise`,
  # `:throw` or `:exit`; and none of them is called without one.
  @behaviour DebtCeiling.Source

  @impl true
  def id, do: :test_callback_source
  @impl true
  def findings(_context, _opts), do: {:ok, []}
  @impl true
  def default_policy, do: act(:default_policy, :ceiling)
  @impl true
  def option_keys, do: act(:option_keys, [])
  @impl true
  def policies, do: act(:policies, [:ceiling, :ledger, :signal])
  @impl true
  def validate_opts(opts), do: act(:validate_opts, {:ok, opts})
  @impl true
  def explain(_opts), do: act(:explain, "explained")
  @impl true
  def needs, do: act(:needs, :source)
  @impl true
  def version, do: act(:version, 1)

  defp act(callback, default) do
    case Process.get({__MODULE__, callback}) do
      nil -> default
      {:return, value} -> value
      :raise -> raise "boom"
      :throw -> throw(:boom)
      :exit -> exit(:boom)
    end
  end
end
