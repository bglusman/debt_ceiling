defmodule DebtCeiling.Rule do
  @moduledoc """
  A source plus options, a policy, a tier and path filters, under a name.

  `digest` is the SHA-256 hex of the rule's definition, used to notice a changed rule. The order of
  keys in `opts` does not affect it.

  `allowed_in` and `exempt_marker` are the rule's keys of those names that the runner applies, for a source
  that reads files and does not take them itself (they are also in `opts`): the files and the marker.
  """

  @enforce_keys [:name, :source, :policy, :tier]
  defstruct [
    :name,
    :source,
    :policy,
    :tier,
    :digest,
    :exempt_marker,
    paths: nil,
    exclude: [],
    allowed_in: [],
    opts: []
  ]

  @type policy :: :ceiling | :ledger | :signal
  @type tier :: :hard | :reviewed | :advisory

  @type t :: %__MODULE__{
          name: atom(),
          source: module(),
          policy: policy(),
          tier: tier(),
          paths: [String.t()] | nil,
          exclude: [String.t()],
          allowed_in: [String.t()],
          exempt_marker: String.t() | Regex.t() | nil,
          opts: keyword(),
          digest: String.t()
        }

  @doc """
  Builds a rule and computes its digest.

  An internal field `:digest_opts` (not a field of the rule) replaces `opts` in the digest, because a
  source may normalise `opts` into terms that differ between loads.
  """
  @spec new(keyword()) :: t()
  def new(fields) do
    {digest_opts, fields} = Keyword.pop(fields, :digest_opts)
    rule = struct!(__MODULE__, fields)
    %{rule | digest: digest(%{rule | opts: digest_opts || rule.opts})}
  end

  # The digest of the rule's definition, independent of option key order.
  @doc false
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = r) do
    term = {r.source, r.policy, r.tier, r.paths, r.exclude, normalize(Enum.sort(r.opts))}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @doc false
  # Whether the rule's source needs compiled code (`c:DebtCeiling.Source.needs/0`).
  @spec compiled?(t()) :: boolean()
  def compiled?(%__MODULE__{source: source}) do
    Code.ensure_loaded?(source) and function_exported?(source, :needs, 0) and
      source.needs() == :compiled
  end

  @doc false
  # `term` with every compiled Regex replaced by what defines it, so that it hashes the same each load.
  @spec stable_term(term()) :: term()
  def stable_term(term), do: normalize(term)

  # A compiled Regex holds a reference on newer OTP versions, so it is replaced by what defines it.
  defp normalize(%Regex{} = regex), do: {:regex, Regex.source(regex), Regex.opts(regex)}
  defp normalize(%_{} = struct), do: struct

  defp normalize(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {normalize(k), normalize(v)} end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> normalize() |> List.to_tuple()

  defp normalize(other), do: other
end
