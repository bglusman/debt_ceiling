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
