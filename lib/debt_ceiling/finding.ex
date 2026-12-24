defmodule DebtCeiling.Finding do
  @moduledoc """
  One occurrence of debt, produced by a source and counted by a rule's policy.

  `file` is relative to the project root with `/` separators. `line` is for display only and never
  takes part in identity. `key` is the ceiling key and defaults to `[file]`. `scope` is the enclosing
  `{module, function, arity}`, `{module, :body}` for code in a module body, or `{module, function}`
  for a scope without an arity, such as Credo's `"MyApp.Mod.fun"`.

  `violation` is the verdict of a source whose rule has `policy: :signal`: the policy counts the
  findings whose `violation` is `true`, and fails the rule when there is one (at the rule's tier). The
  other policies ignore it. A source puts anything else it wants to tell in `data`, which means nothing to
  the package, and nothing that decides.

  `count` is how much the finding adds to its key's row in a ceiling's baseline, a non-negative integer
  (default 1). A source that measures (lines over a limit in a file, say) puts the measure there; a
  finding with `count: 0` makes its key's row with nothing in it, so that the key keeps a ceiling. The
  ledger and signal policies ignore it. A count that is not a non-negative integer is an error of the
  rule.

  A finding is in one file. One that spans several (a module cycle, say) names one in `file` and puts all of
  them in `data[:files]`, so that a reader has one place to look.
  """

  @enforce_keys [:rule, :kind, :file, :message]
  defstruct [
    :rule,
    :kind,
    :file,
    :line,
    :key,
    :scope,
    :message,
    :fingerprint,
    violation: false,
    count: 1,
    data: %{}
  ]

  @type scope :: {module(), atom(), arity()} | {module(), :body} | {module(), atom()} | nil

  @type t :: %__MODULE__{
          rule: atom(),
          kind: atom(),
          file: String.t(),
          line: pos_integer() | nil,
          key: [String.t()],
          scope: scope(),
          message: String.t(),
          fingerprint: String.t() | nil,
          violation: boolean(),
          count: non_neg_integer(),
          data: map()
        }

  @doc """
  Builds a finding from a keyword list, defaulting `key` to `[file]`.

  `:rule`, `:kind`, `:file` and `:message` are required.

      iex> DebtCeiling.Finding.new(rule: :r, kind: :call, file: "lib/a.ex", message: "m").key
      ["lib/a.ex"]
  """
  @spec new(keyword()) :: t()
  def new(fields) do
    finding = struct!(__MODULE__, fields)
    %{finding | key: finding.key || [finding.file]}
  end

  @doc """
  Replaces every run of digits with `N`, so "complexity 14" and "complexity 15" match.

      iex> DebtCeiling.Finding.normalize_message("complexity 14 > 9")
      "complexity N > N"
  """
  @spec normalize_message(String.t()) :: String.t()
  def normalize_message(message), do: String.replace(message, ~r/\d+/, "N")

  @doc """
  Gives each finding without a fingerprint a stable one.

  The fingerprint is the lowercase hex SHA-256 of
  `rule|file|inspect(scope)|normalize_message(message)|occurrence_index`, where the occurrence index counts
  earlier findings (in input order) with the same rule, file, scope and normalized message. Findings that
  already carry a fingerprint keep it and do not take part in the count.
  """
  @spec assign_fingerprints([t()]) :: [t()]
  def assign_fingerprints(findings) do
    {assigned, _counts} =
      Enum.map_reduce(findings, %{}, fn
        %__MODULE__{fingerprint: fp} = finding, counts when is_binary(fp) ->
          {finding, counts}

        finding, counts ->
          identity =
            {finding.rule, finding.file, finding.scope, normalize_message(finding.message)}

          index = Map.get(counts, identity, 0)

          {%{finding | fingerprint: fingerprint(identity, index)},
           Map.put(counts, identity, index + 1)}
      end)

    assigned
  end

  defp fingerprint({rule, file, scope, message}, index) do
    [to_string(rule), file, inspect(scope), message, Integer.to_string(index)]
    |> Enum.join("|")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
