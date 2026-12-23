defmodule DebtCeiling.Source do
  @moduledoc """
  The plugin contract: a source produces findings for a checkout.

  The runner gives `findings/2` the rule's files in `ctx.files`: those under the rule's paths that
  match `file_glob/1` (default `"**/*.{ex,exs}"`, Elixir source), minus the config's and the rule's
  excludes. A source for other files (templates, SQL, JavaScript) returns its glob from
  `file_glob/1`, given the rule's options.

  `findings/2` returns `{:ok, findings}`, or `{:ok, findings, notes}` with lines for the report to print
  under the rule: something the reader should know that is no finding, such as files left out. Notes
  fail nothing. For the base side of a ledger rule they are dropped. `{:error, message}` fails the rule.

  A source whose `needs/0` is `:compiled` reads what a compile of the project leaves behind. The Mix
  tasks then compile the project before any rule runs.

  `option_keys/0` lists the rule keys the source accepts beyond the common ones; a source without it
  accepts none. `validate_opts/1` is called once per rule when the config loads and may normalise the
  options; the options it returns replace the rule's options.

  `default_policy/0` is the policy of a rule that sets none. A source whose findings only make sense
  under some policies lists them in `policies/0`; a rule with another one is a config error.

  A finding's `key` must be a non-empty list of strings (the default, `[file]`, is); any other key
  fails the rule. A finding returned without a `fingerprint` is given one by the runner
  (`DebtCeiling.Finding.assign_fingerprints/1`); set it to choose the identity yourself.

  For a ledger rule under `--base`, the source also runs on a checkout of the base commit, and those
  findings are cached by the base tree, the source's `version/0`, the package version, the rule and
  the config. A ledger source's findings must therefore depend only on the files and its options: not
  on `ctx.today` (a date-driven check is a signal) and not on `ctx.changed_files`, which is `nil` on the
  base side (the ledger policy applies `scope: :changed` itself). Bump `version/0` when a change to the
  source changes its findings.
  """

  @callback id() :: atom()
  @callback findings(DebtCeiling.Context.t(), opts :: keyword()) ::
              {:ok, [DebtCeiling.Finding.t()]}
              | {:ok, [DebtCeiling.Finding.t()], notes :: [String.t()]}
              | {:error, term()}
  @callback default_policy() :: :ceiling | :ledger | :signal
  @callback policies() :: [:ceiling | :ledger | :signal]
  @callback version() :: pos_integer()
  @callback needs() :: :source | :compiled
  @callback explain(opts :: keyword()) :: String.t()
  @callback option_keys() :: [atom()]
  @callback validate_opts(opts :: keyword()) :: {:ok, keyword()} | {:error, String.t()}
  @callback file_glob(opts :: keyword()) :: String.t()

  @optional_callbacks file_glob: 1,
                      default_policy: 0,
                      policies: 0,
                      version: 0,
                      needs: 0,
                      explain: 1,
                      option_keys: 0,
                      validate_opts: 1
end
