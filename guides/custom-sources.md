# Custom sources

A source is the part of a rule that finds the debt. The built-in ones read patterns, regular expressions
and debt tags. Write your own when you can count something they cannot: long lines, slow queries, files
that break a naming rule.

A source is a module that implements the `DebtCeiling.Source` behaviour. A rule names it with `source:`:

```elixir
# .debt_ceiling.exs
[rules: [long_lines: [source: MyApp.Debt.LongLines, max: 120]]]
```

## An example

This source counts the lines that are longer than `max` characters (98 by default). Put it in `lib/`, or
in a package of its own:

```elixir
# The guard keeps production builds working, where debt_ceiling is not installed.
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

      with {:ok, texts} <- read_files(ctx) do
        {:ok,
         for {file, text} <- texts,
             {line, number} <- text |> String.split("\n") |> Enum.with_index(1),
             String.length(line) > max do
           DebtCeiling.Finding.new(
             rule: ctx.rule.name,
             kind: :long_line,
             file: file,
             line: number,
             message: "line longer than #{max}"
           )
         end}
      end
    end

    # A file that cannot be read fails the rule: it must never count as no debt.
    defp read_files(ctx) do
      Enum.reduce_while(ctx.files, {:ok, []}, fn file, {:ok, texts} ->
        case DebtCeiling.Context.read_file(ctx, file) do
          {:ok, text} -> {:cont, {:ok, texts ++ [{file, text}]}}
          {:error, _message} = error -> {:halt, error}
        end
      end)
    end
  end
end
```

Why it is written this way:

- `if Code.ensure_loaded?(DebtCeiling.Source)`: the package is installed for `:dev` and `:test` only. In
  production, `@behaviour DebtCeiling.Source` would warn that the behaviour does not exist, and
  `mix compile --warnings-as-errors` would fail. With the guard, `MIX_ENV=prod mix compile
  --warnings-as-errors` passes and the module is simply not there.
- `ctx.files` are relative to `ctx.root`, with `/` separators. `DebtCeiling.Context.read_file/2` reads one
  (see "Allowed files, exempt lines and reading files" below): a file that cannot be read, or is not valid
  UTF-8, comes back as `{:error, message}`, which `findings/2` returns as it is, so that the rule fails and
  the file does not count as no debt. `File.stream!/1` raises on such a file, which fails the rule too, but
  with a less direct message, and each rule of a run would read the file again.
- `rule: ctx.rule.name` is the name the rule has in `.debt_ceiling.exs`.
- `kind:` is an atom that says what kind of finding this is (`:long_line`). The JSON report shows it.
- The source needs no policy of its own here: `default_policy/0` says `:ceiling`, so a rule that names no
  `policy:` counts the findings per file and the total may only fall. Without `default_policy/0` a rule
  must set `policy:` (`:ceiling`, `:ledger` or `:signal`).

## The contract

`findings/2` returns `{:ok, findings}` for the files in `ctx.files`. Those are the rule's files (its
paths, minus the excludes) that match the source's `file_glob/1`, Elixir source (`"**/*.{ex,exs}"`)
without one. A source for other files (templates, SQL, JavaScript) returns its glob from `file_glob/1`,
given the rule's options. With `{:ok, findings, notes}` it also gives lines to print under the rule, such
as what it left out. Notes fail nothing, and are dropped for the base side of a ledger rule.
`{:error, message}` fails the rule: a count that could not be made is never a zero.

A source that raises, exits, or returns something else is an error that names its module and the shape
it expected.

A finding's key is a non-empty list of strings (`[file]` by default; any other key fails the rule), and a
finding without a fingerprint is given one. Set `fingerprint:` to choose the identity yourself.

The other callbacks are optional: `option_keys/0` (the rule keys the source accepts beyond the common
ones; without it, none), `validate_opts/1` (called once per rule when the config loads; the options it
returns replace the rule's), `policies/0` (the policies the source makes sense under; a rule with another
one is a config error), `version/0` (see ledger sources below), `needs/0` and `explain/1`. Each has its
own documentation in `DebtCeiling.Source`.

## Allowed files, exempt lines and reading files

`allowed_in:` and `exempt_marker:` are keys of every rule on a source that reads files, so a source does
nothing for them. The runner takes the allowed files (exact paths or globs) out of `ctx.files`, and drops
the findings on exempt lines, on HEAD and on the base side alike:

```elixir
# .debt_ceiling.exs
[
  rules: [
    long_lines: [
      source: MyApp.Debt.LongLines,
      allowed_in: ["lib/my_app/generated/**"],
      exempt_marker: "long:ok"
    ]
  ]
]
```

A finding is exempt when its line has a comment with the marker after code, or when it is on or just
below a comment alone on its line that has it: the same meaning for every source, with a regex as a marker
too (see [Exempt lines](configuration.md#exempt-lines), which says how comments are found in files that are
not Elixir). Findings whose own `file` is allowed are dropped as well, so a source that lists files itself
is not stopped by `ctx.files` alone. A finding with no `line` is never exempt, nor is one in a file the
runner cannot read. The keys are also in `opts`. A source that lists `:allowed_in` or `:exempt_marker` in
`option_keys/0` takes the key itself and the runner leaves it alone (the built-in pattern source does for
both, the regex source for `allowed_in:`). A source whose `needs/0` is `:compiled`, like debt tags, refuses
both.

A source that reads Elixir files can use the functions of `DebtCeiling.Context`:

- `DebtCeiling.Context.read_file(ctx, file)` is `{:ok, text}`, or `{:error, message}` for a file that cannot
  be read or is not valid UTF-8 (`"lib/a.ex: not valid UTF-8"`).
- `DebtCeiling.Context.parse_file(ctx, file)` is `{:ok, ast, comments}` as
  `Code.string_to_quoted_with_comments/2` gives them, or `{:error, message}` for those errors and for a
  file that does not parse (`"lib/a.ex:12: missing terminator: end"`). It takes that function's options as
  a third argument (`columns: true`, `token_metadata: true`).

Return an error as it is: `{:error, message}` fails the rule, and a file that could not be read must not
count as no debt. The rules of a run share what they read and parse, so a source that uses these functions
does not read or parse a file again for each rule.

```elixir
def findings(ctx, _opts) do
  Enum.reduce_while(ctx.files, {:ok, []}, fn file, {:ok, found} ->
    case DebtCeiling.Context.parse_file(ctx, file) do
      {:ok, ast, _comments} -> {:cont, {:ok, found ++ count_in(ast, ctx, file)}}
      {:error, _message} = error -> {:halt, error}
    end
  end)
end
```

## A source that measures

Each finding adds `count:` to its key's row (1 unless you say otherwise), and a ceiling's total is the sum.
A source that measures puts the measure there. This one counts the lines of each file above `max`, so a
file that grows by ten lines is a rise of ten, and a file that shrinks is a fall:

```elixir
if Code.ensure_loaded?(DebtCeiling.Source) do
  defmodule MyApp.Debt.LinesOverLimit do
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :lines_over_limit
    @impl true
    def default_policy, do: :ceiling
    @impl true
    def option_keys, do: [:max]

    @impl true
    def findings(ctx, opts) do
      max = Keyword.get(opts, :max, 600)

      Enum.reduce_while(ctx.files, {:ok, []}, fn file, {:ok, found} ->
        case DebtCeiling.Context.read_file(ctx, file) do
          {:ok, text} -> {:cont, {:ok, found ++ over(ctx, file, text, max)}}
          {:error, _message} = error -> {:halt, error}
        end
      end)
    end

    defp over(ctx, file, text, max) do
      lines = text |> String.trim_trailing("\n") |> String.split("\n") |> length()

      if lines > max,
        do: [
          DebtCeiling.Finding.new(
            rule: ctx.rule.name,
            kind: :lines_over_limit,
            file: file,
            message: "#{lines - max} lines over #{max}",
            count: lines - max
          )
        ],
        else: []
    end
  end
end
```

The count is a non-negative integer; anything else fails the rule, like a bad key. A finding with `count: 0`
keeps its key's row in the baseline, with 0: the key then has a ceiling of 0 and a first finding with a count
is a rise. (The built-in debt tags source does this for a tag nobody calls.) The ledger and signal policies
ignore `count:`. In the reports a rise lists the findings of its key and how many there are, which is not
the row's count where the two differ.

A baseline with a row of 0 is an error for alpha.1, which reads counts of 1 and more: it names the line and
says to run `mix debt_ceiling.update`. It is never read as a pass.

## A signal source

A source that judges each finding itself (a size, a date) uses the `:signal` policy. A finding is a
violation when its `violation` field is `true`; the rule's total is the number of violating findings, and
every finding is listed.

```elixir
if Code.ensure_loaded?(DebtCeiling.Source) do
  defmodule MyApp.Debt.BigFiles do
    @behaviour DebtCeiling.Source

    @impl true
    def id, do: :big_files
    @impl true
    def default_policy, do: :signal
    @impl true
    def option_keys, do: [:max_lines]

    @impl true
    def findings(ctx, opts) do
      max = Keyword.get(opts, :max_lines, 300)

      Enum.reduce_while(ctx.files, {:ok, []}, fn file, {:ok, found} ->
        case DebtCeiling.Context.read_file(ctx, file) do
          {:ok, text} -> {:cont, {:ok, found ++ [finding(ctx, file, text, max)]}}
          {:error, _message} = error -> {:halt, error}
        end
      end)
    end

    defp finding(ctx, file, text, max) do
      lines = text |> String.trim_trailing("\n") |> String.split("\n") |> length()

      DebtCeiling.Finding.new(
        rule: ctx.rule.name,
        kind: :big_file,
        file: file,
        message: "#{lines} lines",
        violation: lines > max
      )
    end
  end
end
```

Use the `violation:` field, not a key in `data`: `data` is yours, and the policy reads only `violation`.

## When the project compiles first

When a rule's source is a module of your own, the Mix tasks compile the project before they run, so a
source in your `lib/` works on a fresh checkout (CI included) and never runs stale code. This holds
however `.debt_ceiling.exs` comes to name the module. They compile too when a rule they run is on
`:debt_tags`, or on another source whose `needs/0` is `:compiled`. A source from a dependency does not
make them compile the project. With only pattern and regex rules nothing is compiled, so when your build
generates source files, compile before the check. Warnings are never errors in that compile, so a
[strict tag](debt-tags.md#warnings) cannot stop `mix debt_ceiling.update`. When the project does not
compile, the task stops with exit status 1 before any rule runs, and writes nothing.

## A Mix project of its own

A source in the app's `lib/`, or one that `.debt_ceiling.exs` loads, makes every run compile the whole app, and
`debt_ceiling` has to be a dependency of the app. For a large app, keep the sources in a small Mix project
beside it that has the package as its only dependency, and run the tasks with that project's `mix.exs`:

```
bin/debt_ceiling/mix.exs
bin/debt_ceiling/lib/long_lines.ex
.debt_ceiling.exs
```

```elixir
# bin/debt_ceiling/mix.exs
defmodule DebtTools.MixProject do
  use Mix.Project

  # Mix resolves these paths, and a `path:` dependency's, from the directory it runs in, the repository
  # root, not from this file.
  @dir "bin/debt_ceiling"

  def project do
    [
      app: :debt_tools,
      version: "0.0.0",
      elixir: "~> 1.17",
      elixirc_paths: ["#{@dir}/lib"],
      build_path: "#{@dir}/_build",
      deps_path: "#{@dir}/deps",
      lockfile: "#{@dir}/mix.lock",
      deps: [{:debt_ceiling, "~> 0.1.0-alpha.2"}]
    ]
  end
end
```

Its source is the one above, with the `if Code.ensure_loaded?` guard left out (the package is always there).
Name it in the config as usual (`source: DebtTools.LongLines`) and run from the repository root:

```
MIX_EXS=bin/debt_ceiling/mix.exs mix deps.get
MIX_EXS=bin/debt_ceiling/mix.exs mix debt_ceiling --check
```

What this does, tried on a fresh project:

- **The root is the current directory**, so `.debt_ceiling.exs` and `.debt_ceiling/` stay at the repository
  root, as do the paths in the baselines and the rules' `paths:`. Nothing is written in `bin/debt_ceiling/`
  but its own build.
- **`elixirc_paths:`, `build_path:`, `deps_path:` and `lockfile:` must be spelled out**, as above. Left at
  their defaults they mean the repository root's: the sidecar would compile the app's own `lib/`, put its
  dependencies in the app's `_build/` and `deps/`, and write its lock entries into the app's `mix.lock`.
  Add `/bin/debt_ceiling/_build/` and `/bin/debt_ceiling/deps/` to `.gitignore`, and commit
  `bin/debt_ceiling/mix.lock` if it has one.
- **`--base` works.** The base side's baselines are read from git, and a ledger rule's base checkout is
  made under `_build/debt_ceiling/` at the repository root (a `.gitignore` with `/_build/` covers it).
- **A `path:` dependency is resolved from the repository root as well**, like `@dir`: for a checkout of the
  package next to the repository, `deps: [{:debt_ceiling, path: "../debt_ceiling"}]` is a path from the
  repository root, not from `bin/debt_ceiling/`.
- **The installer is not needed.** `mix igniter.install debt_ceiling` edits the app's `mix.exs` and sets up
  the compiler and tracer for debt tags; the sidecar has neither. It also does not need the app's
  dependencies: the app is never compiled.
- **`.formatter.exs`** does not cover `bin/debt_ceiling/` unless you add
  `"bin/debt_ceiling/{mix.exs,lib/**/*.ex}"` to its `inputs:`.
- **Debt tags cannot be used this way.** They are read from the app's compiled code, and the sidecar compiles
  only itself. A rule on `source: :debt_tags` then fails with an error that says the app's files are not
  compiled and that `MIX_EXS` is set, never counting them as zero. Run that rule from the app's own
  `mix.exs`: leave `MIX_EXS` out (and give the two runs different rules with `--rule`, or the sidecar's run
  will report the error for it).

## Ledger sources

Under the `:ledger` policy the source also runs on a checkout of the base commit. Its findings are cached
by the base tree, the source's `version/0`, the package version, the rule and the config. So a ledger
source's findings must depend only on the files and its options: not on `ctx.today` (a check that depends
on a date is a signal) and not on `ctx.changed_files`, which is `nil` on the base side (the ledger policy
applies `scope: :changed` itself). Bump `version/0` when a change to the source changes its findings.
A ledger rule refuses a source whose `needs/0` is `:compiled`, with or without a base.

A module cycle is in several files and a finding has one `file`: name one file, and put the rest in
`data.files`.
