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

  A source that reads files can use `DebtCeiling.Context.read_file/2` and `DebtCeiling.Context.parse_file/3`,
  which give the errors the pattern source gives. The rule's `allowed_in:` files are not in `ctx.files`, and
  the findings on lines with its `exempt_marker:` are dropped, with nothing done by the source.

  A finding's `key` must be a non-empty list of strings (the default, `[file]`, is); any other key
  fails the rule. A finding returned without a `fingerprint` is given one by the runner
  (`DebtCeiling.Finding.assign_fingerprints/1`); set it to choose the identity yourself.

  For a ledger rule under `--base`, the source also runs on a checkout of the base commit, and those
  findings are cached by the base tree, the source's `version/0`, the package version, the rule and
  the config. A ledger source's findings must therefore depend only on the files and its options: not
  on `ctx.today` (a date-driven check is a signal) and not on `ctx.changed_files`, which is `nil` on the
  base side (the ledger policy applies `scope: :changed` itself). Bump `version/0` when a change to the
  source changes its findings.

  ## Signals

  Under `policy: :signal` the source judges each finding itself: it sets `violation: true` on the
  `DebtCeiling.Finding`s that are over its limit (a threshold, a date), and the rule fails, at its tier,
  when there is one. Every finding is reported, violating or not. `data` is for whatever else the source
  wants to say; nothing in it decides, so `data: %{violation: true}` is not a violation.

  ## An example

  Put the source in `lib/` of the project. The package is usually installed `only: [:dev, :test]`, so the
  guard keeps a production build, where it is not there, from warning about a behaviour that does not exist.

      # lib/my_app/debt/long_lines.ex
      if Code.ensure_loaded?(DebtCeiling.Source) do
        defmodule MyApp.Debt.LongLines do
          @behaviour DebtCeiling.Source

          @impl true
          def id, do: :long_lines
          @impl true
          def default_policy, do: :ceiling
          @impl true
          def option_keys, do: [:max]

          @impl true
          def findings(ctx, opts) do
            max = Keyword.get(opts, :max, 98)

            {:ok,
             for file <- ctx.files,
                 {line, number} <- ctx.root |> Path.join(file) |> File.stream!() |> Stream.with_index(1),
                 String.length(line) > max do
               DebtCeiling.Finding.new(
                 rule: ctx.rule.name,
                 kind: :long_line,
                 file: file,
                 line: number,
                 message: "line longer than \#{max}"
               )
             end}
          end
        end
      end

      # .debt_ceiling.exs
      [rules: [long_lines: [source: MyApp.Debt.LongLines, max: 120]]]
  """

  @doc """
  The source's name, an atom, as `mix debt_ceiling.explain` and the reports show it.
  """
  @callback id() :: atom()

  @doc """
  Finds the debt in `ctx.files` (paths relative to `ctx.root`, so read `Path.join(ctx.root, file)`).

  Set `rule: ctx.rule.name` on each `DebtCeiling.Finding`. `opts` are the rule's own options (those named
  by `option_keys/0`). `{:error, message}` fails the rule at its tier; a raise does too, naming the
  source.
  """
  @callback findings(DebtCeiling.Context.t(), opts :: keyword()) ::
              {:ok, [DebtCeiling.Finding.t()]}
              | {:ok, [DebtCeiling.Finding.t()], notes :: [String.t()]}
              | {:error, term()}

  @doc """
  The policy of a rule that sets none: `:ceiling`, `:ledger` or `:signal`.

  Without this callback a rule must say `policy:` itself.
  """
  @callback default_policy() :: :ceiling | :ledger | :signal

  @doc """
  The policies the source's findings make sense under, when not every one does.

  A rule with another policy is a config error.
  """
  @callback policies() :: [:ceiling | :ledger | :signal]

  @doc """
  A number that changes when a change to the source changes its findings (default 1).

  A ledger rule's base findings are cached by it.
  """
  @callback version() :: pos_integer()

  @doc """
  `:source` (default) for a source that reads files, `:compiled` for one that needs the project compiled first.
  """
  @callback needs() :: :source | :compiled

  @doc """
  A sentence or two for `mix debt_ceiling.explain`: what the rule counts, given its options.
  """
  @callback explain(opts :: keyword()) :: String.t()

  @doc """
  The rule keys the source accepts beyond the common ones (`source`, `policy`, `tier`, `paths`, `exclude`,
  `message`, and for a source that reads files, `allowed_in` and `exempt_marker`).

  The runner applies `allowed_in` and `exempt_marker` itself, unless the source lists them here to take them
  itself (the built-in pattern and regex sources do). A source whose `needs/0` is `:compiled` accepts neither.
  """
  @callback option_keys() :: [atom()]

  @doc """
  Checks, and may normalise, the rule's options when the config loads.

  `{:error, message}` is a config error that names the rule.
  """
  @callback validate_opts(opts :: keyword()) :: {:ok, keyword()} | {:error, String.t()}

  @doc """
  The glob that selects the files the source reads, from the rule's options (default `"**/*.{ex,exs}"`).
  """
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
