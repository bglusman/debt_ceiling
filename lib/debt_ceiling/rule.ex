defmodule DebtCeiling.Rule do
  @moduledoc """
  A source plus options, a policy, a tier and path filters, under a name.

  `digest` is the SHA-256 hex of the rule's definition, used to notice a changed rule. The order of
  keys in `opts` does not affect it.
  """

  @enforce_keys [:name, :source, :policy, :tier]
  defstruct [:name, :source, :policy, :tier, :digest, paths: nil, exclude: [], opts: []]

  @type policy :: :ceiling | :ledger | :signal
  @type tier :: :hard | :reviewed | :advisory

  @type t :: %__MODULE__{
          name: atom(),
          source: module(),
          policy: policy(),
          tier: tier(),
          paths: [String.t()] | nil,
          exclude: [String.t()],
          opts: keyword(),
          digest: String.t()
        }

  @doc "Builds a rule and computes its digest."
  @spec new(keyword()) :: t()
  def new(fields) do
    rule = struct!(__MODULE__, fields)
    %{rule | digest: digest(rule)}
  end

  @doc "The digest of the rule's definition, independent of option key order."
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = r) do
    term = {r.source, r.policy, r.tier, r.paths, r.exclude, Enum.sort(r.opts)}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
