defmodule DebtCeiling.Source do
  @moduledoc """
  The plugin contract: a source produces findings for a checkout.

  `option_keys/0` lists the rule keys the source accepts beyond the common ones; a source without it
  accepts none. `validate_opts/1` is called once per rule when the config loads and may normalise the
  options; the options it returns replace the rule's options.
  """

  @callback id() :: atom()
  @callback findings(DebtCeiling.Context.t(), opts :: keyword()) ::
              {:ok, [DebtCeiling.Finding.t()]} | {:error, term()}
  @callback default_policy() :: :ceiling | :ledger | :signal
  @callback version() :: pos_integer()
  @callback needs() :: :source | :compiled
  @callback explain(opts :: keyword()) :: String.t()
  @callback option_keys() :: [atom()]
  @callback validate_opts(opts :: keyword()) :: {:ok, keyword()} | {:error, String.t()}

  @optional_callbacks default_policy: 0,
                      version: 0,
                      needs: 0,
                      explain: 1,
                      option_keys: 0,
                      validate_opts: 1
end
