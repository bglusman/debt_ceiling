Looking for the Ruby gem? See the [master branch](https://github.com/bglusman/debt_ceiling/tree/master).

# DebtCeiling

`debt_ceiling` keeps technical debt in an Elixir project from growing, and makes it shrink on purpose. Its
core is a ratchet: for each rule, the amount of debt may fall but never rise. Today it counts patterns in
your code and calls of functions you tag as debt; Credo checks, structure analysis and git history are
planned as further sources (see [Status](#status)).

## Status

This is an alpha: the config keys and the baseline format may still change before 0.1.0.

Version 0.1 is the engine: the ratchet, pattern and regex rules, [debt tags](#debt-tags), the `ceiling`,
`ledger` and `signal` policies, `--base` comparison for CI, and terminal and JSON reports.

Planned, not in 0.1 yet:

- the Credo adapter (Credo checks as a rule's source);
- the structure pack (runtime cycles, fixed-shape maps) and hotspots (files by size and fix commits);
- packs in general: `packs:` is read, but no pack ships yet, so any pack name is an error;
- the Markdown report and the sticky PR comment.

## Installation

```
mix igniter.install debt_ceiling
```

This needs [Igniter](https://hexdocs.pm/igniter): if you do not have it, run
`mix archive.install hex igniter_new` first. It shows what it will change and asks before it writes:

- the dependency, in `:dev` and `:test` only;
- `.debt_ceiling.exs`, with a few rules to start from: calls of code you [tag as debt](#debt-tags), config
  reads, `Process.sleep`, `String.to_atom`, leftover `IO.inspect` and `dbg`, TODOs;
- the compiler and tracer that rule needs, next to the compilers and tracers your `mix.exs` has (in an
  umbrella, each app's). Where that has to be done by hand, or `docs:` in `elixirc_options` is false or
  computed, the rule is commented out and the installer says why;
- `.github/workflows/debt_ceiling.yml`, which checks pull requests and pushes to `main` or `master`, if
  the project has a `.github` directory (`--ci` writes it anyway, `--no-ci` does not).

Then it counts today's debt into `.debt_ceiling/`, or says what to run if the dependency is not installed
in `:dev`. Commit all of it. It leaves an existing config or workflow alone, and a second run changes
nothing. In an umbrella, run it at the root. `--dry-run` and `--yes` are Igniter's; see
`mix help debt_ceiling.install`.

If `mix deps.compile` then fails on `Mix.Tasks.PhoenixLiveView.Upgrade`, which can follow any
`mix igniter.install` in a Phoenix project, run `mix deps.compile phoenix_live_view --force` once.

By hand: add the dependency, write a [config](#configuration-debt_ceilingexs), run `mix debt_ceiling` and
commit what it writes.

```elixir
def deps do
  [
    {:debt_ceiling, "~> 0.1.0-alpha", only: [:dev, :test], runtime: false}
  ]
end
```

It needs Elixir 1.17 or later and has no runtime dependencies (Igniter is optional, for the installer
only). CI tests Elixir 1.17, 1.18, 1.19 and 1.20.

## Configuration: `.debt_ceiling.exs`

The config lives in `.debt_ceiling.exs` at the project root (the umbrella root in an umbrella). It is
evaluated as Elixir and returns a keyword list. Without it every task stops with an error. A
minimal config:

```elixir
[
  rules: [
    config_reads: [
      pattern: {:call, Application, [:get_env, :fetch_env, :fetch_env!]},
      allowed_in: ["lib/my_app/settings.ex"],
      message: "Read config through MyApp.Settings."
    ]
  ]
]
```

Run `mix debt_ceiling`: it counts the calls, writes `.debt_ceiling/config_reads.txt` and prints
`Updated .debt_ceiling/config_reads.txt (none -> 14). Commit this change.` Commit the file. From then on
the count may fall, never rise.

### Top-level keys

| Key                        | Default                                         | Meaning                                                                                                                                  |
| -------------------------- | ----------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `paths:`                   | `["lib"]`, or every `apps/*/lib` in an umbrella | Directories (searched recursively) and single files the rules read.                                                                      |
| `exclude:`                 | `[]`                                            | Entries without glob characters (`*?[{`) are directory prefixes; anything else is a glob matched against the path from the project root. |
| `rules:`                   | `[]`                                            | The rules, by name.                                                                                                                      |
| `packs:`                   | `[]`                                            | Planned: no pack ships in 0.1.                                                                                                           |
| `strict:`                  | `false`                                         | `true` makes every debt tag strict: a new call can fail a compile (see [Debt tags](#debt-tags)).                             |
| `debt_tags:`               | `[]`                                            | Tags for code the project cannot edit (see [Debt tags](#debt-tags)).                                                         |
| `deadlines:`               | `[on_due: :warn]`                               | `[on_due: :fail]` fails the run for overdue debt tags (see [Deadlines](#deadlines)).                                                     |

Paths and excludes are relative to the project root and normalized (`./lib`, `lib/` and `lib` are the
same); an absolute path, or one with a `..` segment, is a config error. Dot files and dot directories
are skipped when a directory is walked. An unknown key, in the config or in a rule, is an error naming
the known ones, and so is a key given twice.

A path you name in `paths:` (top-level or a rule's) that does not exist is an error of the rule (see
[Tiers](#tiers)), `configured path <path> does not exist`, so a typo or a renamed directory is never
counted as a fall to zero. The default paths may be missing.

### Rules

A rule is a name and a keyword list. The name becomes the baseline file's name, so it is made of ASCII
letters, digits, `_`, `.` and `-`, does not start with `.` or `-`, and appears once in `rules:`. Two
names may not differ only in case (`alpha` and `Alpha` would share a file on macOS and Windows).

Keys every rule takes:

- `source:` - `:pattern`, `:regex`, `:debt_tags`, or a module implementing `DebtCeiling.Source`. A rule with
  `pattern:` and no `source:` is a pattern rule.
- `policy:` - `:ceiling` (the default for the built-in sources), `:ledger` or `:signal`. See
  [Policies](#policies).
- `tier:` - what a violation does. See [Tiers](#tiers).
- `paths:` - replaces the top-level `paths:` for this rule (`paths: []` selects nothing).
- `exclude:` - added to the top-level `exclude:`.
- `message:` - what to do about a violation; printed under a rule that rose (or, for a ledger, has new
  findings).

Ledger rules also take `scope:` and `count_changed:` (see [Policies](#policies)); other policies refuse
them.

### Pattern rules

A pattern rule counts occurrences of a pattern in `.ex` and `.exs` files, on the AST only: nothing is
compiled, and aliases and imports are resolved.

```elixir
[
  rules: [
    # Remote calls (also piped calls, with or without parentheses, and captures). Give one function
    # name, a list, or :any, and optionally an arity.
    config_reads: [pattern: {:call, Application, [:get_env, :fetch_env]}],
    sleeps: [pattern: {:call, Process, :sleep, 1}, tier: :reviewed],
    # Each reference to a module, aliases expanded (not the alias line itself). An Elixir module
    # written as an atom counts; an Erlang module (:ets) counts only in calls and captures. A module
    # held in a variable cannot be seen.
    legacy_client: [pattern: {:module, MyApp.LegacyClient}],
    # %Module{} construction, match or update.
    raw_uris: [pattern: {:struct, URI}],
    # Each @name, set or read.
    compile_env: [pattern: {:attribute, :compile_env}],
    # A structural match: `_` and variables match anything, metadata is ignored, aliases in the
    # pattern are taken as full names, and pipes are read as calls (`:k |> Process.put(:v)` matches).
    process_dictionary: [
      pattern: {:match, quote(do: Process.put(_, _))},
      exempt_marker: "debt_ceiling:ok",
      message: "Keep state in a process, not the process dictionary."
    ]
  ]
]
```

Options:

- `pattern:` (required) - one of the forms above.
- `allowed_in:` - files (exact paths or globs) where nothing is counted, such as the one module allowed
  to read config.
- `exempt_marker:` - a comment text. A comment containing it after code exempts that line; a comment
  line containing it exempts the next line.

Calls and structs inside typespecs do not count. An unqualified call counts when its module is
imported and the import's `only:`/`except:` allow it (with `:any`, only when `only:` names it).

### Regex rules

A regex rule counts matches of a regular expression in any text file, one finding per match.

```elixir
[
  rules: [
    todos: [source: :regex, regex: ~r/\bTODO\b/, glob: "**/*.{ex,exs}"],
    sql_strings: [
      source: :regex,
      regex: "SELECT .* FROM",
      paths: ["lib", "priv/repo"],
      allowed_in: ["lib/my_app/reports/**"],
      exempt_marker: "sql:ok"
    ]
  ]
]
```

Options:

- `regex:` (required) - a `Regex` (its flags are kept) or a string, compiled with `[:unicode]`. A string
  that does not compile, or an empty regex or string, is a config error.
- `glob:` - which files to read under the rule's paths (default `"**/*"`).
- `allowed_in:` - files (exact paths or globs) where nothing is counted.
- `exempt_marker:` - as in pattern rules: the text on a line where a match starts exempts that line
  only; on a line with no match it exempts the next line.

A file with a NUL byte in its first 8 KB is skipped as binary. A file that is not valid UTF-8 fails a
unicode regex's rule (a string regex, or one with the `u` flag) rather than counting as zero; a regex
without `u` reads it as bytes. Narrow `glob:` to leave such files out.

### Custom sources

A source is a module implementing `DebtCeiling.Source`: `id/0` and `findings/2`, which returns
`{:ok, findings}` for the files in `ctx.files`. Those are the rule's files (its paths, minus the
excludes) that match the source's `file_glob/1`, Elixir source (`"**/*.{ex,exs}"`) without one. With
`{:ok, findings, notes}` it also gives lines to print under the rule, such as what it left out. A
finding's key is a non-empty list of strings (`[file]` by default), and a finding without a
fingerprint is given one. A rule names it with `source:`, as in
`slow_queries: [source: MyApp.Debt.SlowQueries, policy: :ledger]`.

When a rule's source is a module of your own, the Mix tasks compile the project before they run, so a
source in your `lib/` works on a fresh checkout (CI included) and never runs stale code. They do so too
when a rule they run is on `:debt_tags`, or on another source whose `needs/0` is `:compiled`. With only
pattern and regex rules nothing is compiled, so when your build generates source files, compile before the
check. Warnings are never errors in that compile, so a [strict tag](#debt-tags) cannot stop
`mix debt_ceiling.update`. When the project does not compile, the task stops with exit status 1 before any
rule runs, and writes nothing.

### Policies

- **ceiling** - findings are counted per key (the file), and the gate is the rule's total: a total above
  the baseline's total is a violation, and the report names the files whose rows rose. Moving occurrences
  between files passes; adding one does not. Ceiling rules have a [baseline file](#baseline-files).
- **ledger** - findings are compared one by one, by fingerprint (rule, file, enclosing function and
  message, not the line), between the base side and HEAD; new findings are violations. Findings that
  share all of those (any two matches in a file, for a regex rule) are told apart by their order only: the
  last one is listed as new, and replacing one with another goes unnoticed. It needs `--base`: without
  one, every finding is reported and none is a violation. The base side runs on a temporary
  `git worktree` of the base commit with HEAD's config, cached under `_build/debt_ceiling/cache/ledger`.
  No baseline file. Options:
  - `scope:` - `:all` (default) or `:changed`: only findings in the files the branch changed count, on
    both sides.
  - `count_changed:` - `true` also counts a finding whose data changed as new (default `false`).
- **signal** - for sources that judge each finding themselves (a threshold, a date); a finding with
  `violation: true` (a field of `DebtCeiling.Finding`) is a violation. No built-in source produces signals in 0.1 (hotspots are
  planned).

```elixir
[
  rules: [
    new_process_dictionary: [
      pattern: {:match, quote(do: Process.put(_, _))},
      policy: :ledger,
      scope: :changed,
      tier: :reviewed
    ]
  ]
]
```

### Tiers

- `:hard` - a violation fails the run (exit 1). The default for ceiling rules.
- `:reviewed` - a violation passes but is listed as `REVIEW` for the reviewer.
- `:advisory` - a violation is reported only. The default for ledger and signal rules.

A source that fails (an unreadable file, a missing configured path) is an error, never a count of zero: a
failure of a hard rule, and `REVIEW` for any other, advisory ones too. A project that does not compile
fails the run whatever the tier. A baseline with merge conflict markers, or one that does not parse, fails
its rule whatever the tier, and so does an overdue debt tag with [`on_due: :fail`](#deadlines).

## Commands

### `mix debt_ceiling`

```
mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]
```

The local run counts every rule and prints the report. It rewrites a ceiling rule's baseline when the
rows differ from the counts and the total did not rise, against the committed baseline or, with
`--base`, the base side (so a fall is kept and rows follow moved code), and prints each file it wrote:
`Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.` It never raises a total,
does not seed a missing baseline above the base side's total, and writes nothing for a rule whose
source or base-side baseline could not be read.

- `--check` - CI mode: writes nothing. Also fails a rule whose committed total is above its count (a fall
  nobody committed) and a ceiling rule with no committed baseline, whatever the tier. Stale rows with an
  unchanged total pass.
- `--base REF` - also compare with the base side of `REF` (see [CI](#ci-and---base)).
- `--rule NAME` - run only this rule; repeat for more.
- `--today YYYY-MM-DD` - the date the run treats as today (default: today, UTC), for
  [deadlines](#deadlines). The report goes by it; what the compiler prints does not.

Exit status: 1 when any rule fails (a hard violation, a hard rule whose source failed, a baseline in
conflict or unreadable, an overdue debt tag with `on_due: :fail`, or a `--check` failure), when the project had to compile and did not, or on a
usage error; otherwise 0, whatever the reviewed and advisory rules found.

### `mix debt_ceiling.update`

```
mix debt_ceiling.update [--rule NAME]... [--base REF]
```

Rewrites the baselines to the current counts, rises included. A rise is for a rule with `tier: :reviewed`:
`--base` in CI still refuses a rise of a hard rule, so to land an agreed one set the rule's `tier: :reviewed`
in the same pull request (the report lists it for the reviewer), and set it back in the next. For one line
of code, `exempt_marker:` takes it out of the count without a rise. It also replaces a baseline that holds merge conflict markers, which is how a
conflict in a baseline file is resolved. With `--base`, a rise it wrote is still reported against the base
side (and fails a hard rule). An overdue debt tag never fails an update.

### `mix debt_ceiling.report`

```
mix debt_ceiling.report [--format terminal|json] [--base REF] [--rule NAME]... [--today YYYY-MM-DD] [--out PATH]
```

Renders the report without writing any baseline, and exits 0 whatever it finds (gate with
`mix debt_ceiling --check`). JSON (`"schema": 1`, every finding with its fingerprint) is written only to
`--out`, so compiler output on stdout cannot corrupt it.

### `mix debt_ceiling.explain`

```
mix debt_ceiling.explain RULE
```

Prints the rule's message, source, policy, tier, paths and excludes, and what it counts: the pattern or
regex, where it is allowed and what exempts a line.

## Debt tags

Tag the code that is debt, where it is:

```elixir
@doc debt: [reason: "pricing v1", instead: "MyApp.Pricing.quote/2", until: ~D[2027-06-30]]
def compute(product, market), do: ...
```

`@moduledoc debt: [...]` tags a module, and `debt_tags:` in `.debt_ceiling.exs` tags code the project
cannot edit, such as `debt_tags: [{HTTPoison, reason: "use Req"}]`. When both tag the same function or
module, the config's tag is used. A function with default arguments is one function with one ceiling:
with `def compute(a, b \\ 1)`, calls of `compute/1` and `compute/2` both count for `compute/2`. A config
tag may name either, but that is read from the docs: tag each arity of a function in Elixir itself or in a
package [compiled without docs](#warnings).

### Setup

The [installer](#installation) does all of this. By hand: a tracer records the calls while the project
compiles, and a compiler warns about new ones. Both go in `mix.exs`, only in the environments the
dependency is installed in: without the condition, `MIX_ENV=prod mix compile` fails. Extend the list for
environments of your own.

In an umbrella, the dependency, the compiler and the tracer go in each app's `mix.exs`, and
`.debt_ceiling.exs` goes next to the root's. Run the tasks from the root.

```elixir
def project do
  [
    # ...
    compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
    elixirc_options: [
      tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])
    ]
  ]
end
```

In `.debt_ceiling.exs`, one rule counts the calls:

```elixir
[
  rules: [debt_calls: [source: :debt_tags]],
  debt_tags: [
    {{Jason, :decode!, 1}, reason: "raises on bad input", instead: "MyApp.JSON.decode/1"}
  ]
]
```

Run `mix debt_ceiling` and commit `.debt_ceiling/debt_calls.txt`.

The rule counts what the environment it runs in compiles, so run it in the same one everywhere. That is
`:dev` as long as nothing sets another, on your machine and in the [workflow](#ci-and---base) alike. To
count in `:test`, for `test/support` say, choose it in `mix.exs` (the root's in an umbrella), which both
follow:

```elixir
def cli do
  [
    preferred_envs: [
      debt_ceiling: :test,
      "debt_ceiling.update": :test,
      "debt_ceiling.report": :test,
      "debt_ceiling.explain": :test
    ]
  ]
end
```

A `MIX_ENV` in the environment wins over that: if your CI sets one for all its jobs, use it here too. The
report then names it below a failure, as it does when a tag is gone.

### What the rule counts

Each tagged function or module has a ceiling of its own: moving a call from one to another is a rise.
The baseline has a row for each file, caller and tagged function, and a `(tag)` row for the tag itself,
so a total is the calls plus one:

```
lib/my_app/orders.ex	MyApp.Orders.total/1	MyApp.Pricing.compute/2	1
lib/my_app/pricing.ex	(tag)	MyApp.Pricing.compute/2	1
```

When a tag is removed or renamed, its calls are no longer counted, though they may still be there. The
report says so, also under `--base`, and does not fail for it:

```
note: gone MyApp.Pricing.compute/2 (base 3): its tag was removed or renamed, or is not compiled in this environment (or is a dependency's, no longer called)
```

Because of the `(tag)` row, the first new call of a function nobody calls is a rise too. A new tag starts
with the calls it has, and the report lists it. The policy is always `:ceiling`. The one option is
`count_macro_generated: false`, which leaves out calls a macro generates with `generated: true` or
`location: :keep`.

A dependency may have tags of its own; one of those counts from your first call on. To refuse that call
too, tag the function in `debt_tags:`.

Not counted:

- calls from inside a tagged module itself;
- dynamic calls (`apply/3`, a module in a variable, `struct/2`);
- a struct in module-body code (e.g. `@default %S{}`);
- calls in a module created in a process spawned during compilation (`Module.create/3` in `Task.async/1`);
- calls in code compiled during compilation with no file name (`Code.compile_string/1`);
- calls from Erlang modules (`src/*.erl`), as the tracer sees only what the Elixir compiler compiles;
- calls to `Kernel`, `Kernel.SpecialForms` and `Module` (a config tag on one is an error);
- code in dependencies, and files outside the rule's paths;
- `.exs` files: Mix does not compile scripts and tests, so their calls are not recorded. The report notes
  how many it left out; one named in the rule's own `paths:` fails the rule.

A tag in `debt_tags:` on a function that its module does not have (a typo, or a function that is gone)
counts nothing either. The report and the compiler say so.

A `.ex` file in the rule's paths that the current environment does not compile (`test/support` in `:dev`)
fails the rule, as its calls are unknown: run the task in the environment that compiles it, or leave the
file out with `paths:` or `exclude:`.

The project is compiled first, and the rule needs a record of each file as it is now. When one is missing
or out of date, as with a `_build` from a CI cache, it compiles once more with `--force`. If that does not
help, or if an app with counted files has no tracer, the rule fails: it never counts such a file as zero.

### Warnings

The compiler warns when code starts to call tagged code:

```
debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
  Use MyApp.Pricing.quote/2. This raises its ceiling 14 -> 15; CI refuses the rise.
```

These are warnings; a compile still succeeds. With `mix compile --warnings-as-errors`, or
`warnings_as_errors: true` in `elixirc_options`, a new call that raises the ceiling fails it if its tag
has `strict: true`, or has no `strict:` of its own and the config sets `strict: true`.
`mix test --warnings-as-errors` does not pass the switch to the compiler, so set the option for the test
environment if you want that.

The tags of code compiled with `docs: false` cannot be read (the config's still work). The compiler says so
but fails nothing for it, even if a tag is strict and warnings are errors. In `mix debt_ceiling` it is an
error of the `:debt_tags` rule until the docs are back: exit 1 for a `:hard` rule (the default), and the
baseline stays as it is. If you have a baseline but no such rule, `mix debt_ceiling` checks nothing there,
and the compiler's line is all you get.

The same goes for a package compiled without docs, once the baseline has a tag of it. If the package itself
sets `docs: false`, tag its code in `debt_tags:`. Before that, a report only notes that its tags cannot be
read, if you call it. A tag in `debt_tags:` on one arity of its function gets a note with the function's
other arities, and fails the rule when the ceiling would fall while calls of those are not counted.

In an umbrella a ceiling is one total over all apps, so a new call may stay undecided, and fail nothing,
until a later app is compiled: compile from the umbrella's root to have every call decided. From an app's
directory, Mix compiles its dependencies with `--no-warnings-as-errors`, so a new call in one of them is
reported but does not fail that compile. Declare the apps an app calls (`in_umbrella: true`): the first
compile can miss the tags of one that is not declared, as Mix may compile it later. The next compile
finds them.

### Deadlines

A tag's `until:` is a date to be rid of the calls by. The day after, the tag is overdue. By default that
fails nothing, but it is hard to miss: the report starts with it, and names three files at most (the JSON
report has them all, in `"overdue"`).

```
Overdue debt
  MyApp.Pricing.compute/2 was due 2027-06-30 (12 days ago): pricing v1. 14 call sites in lib/my_app/cart.ex, lib/my_app/orders.ex, lib/my_app/quotes.ex and 2 more.
```

The compiler prints the calls of it in the files just compiled, old calls too, before the new calls. A file
with more than one caller gets one line, and after ten lines there is only a number:

```
debt: MyApp.Orders.total/1 calls MyApp.Pricing.compute/2, overdue since 2027-06-30 (12 days): pricing v1.
debt: 10 calls of MyApp.Pricing.compute/2 in lib/my_app/cart.ex, overdue since 2027-06-30 (12 days): pricing v1.
```

Deadlines are for the tags you write. A dependency's own `until:` is shown when you start to call its code,
and never makes a tag overdue. To hold yourself to a date, tag the function in `debt_tags:` with an `until:`
of your own.

To fail on the date, say so in the tag, or for every tag in `.debt_ceiling.exs`. The tag's own setting wins,
so `on_due: :warn` in a tag leaves it out of the project's rule:

```elixir
@doc debt: [reason: "pricing v1", until: ~D[2027-06-30], on_due: :fail]
```

```elixir
[
  rules: [debt_calls: [source: :debt_tags]],
  deadlines: [on_due: :fail]
]
```

From the day after, `mix debt_ceiling` and `--check` then fail while the tag has a call left, whatever the
rule's tier. **That is on every pull request, on the merge queue, and on a rerun of an old commit, though none
of them touched the code**, until the calls are gone or someone moves the date in a reviewed commit.
`mix debt_ceiling --today 2027-07-01` shows what will be overdue by then.

| Command, with such a tag   | Baseline                                                | Exit status |
| -------------------------- | ------------------------------------------------------- | ----------- |
| `mix debt_ceiling`         | Written as without it: a call you removed stays removed | 1           |
| `mix debt_ceiling --check` | Not written, as always                                  | 1           |
| `mix debt_ceiling.update`  | Written; the rule is shown as `REVIEW`                  | 0           |
| `mix debt_ceiling.report`  | Not written, as always                                  | 0           |
| `mix compile`              | Not written, as always                                  | 0           |

An update can fail for its own reasons, such as a rise under `--base`. A compile never fails for a date, with
`--warnings-as-errors` and `strict: true` neither.

- Today is the date in UTC, so CI and every laptop agree. West of Greenwich a tag is thus overdue some hours
  before the day ends.
- A tag without calls is never overdue.
- A mistyped deadline is not taken for no deadline. The report names a tag with a bad `until:`
  (`"2027-06-30"`), a bad `on_due:`, an `on_due:` without `until:`, or an unknown key (`untill:`), and while
  it has calls the rule is `REVIEW`, or fails if `on_due: :fail` applies. In `debt_tags:` each is a config
  error.
- `on_due:` works through the rule on `:debt_tags`. Without that rule, only the compiler looks at dates.

### What it costs

The tracer and the compiler make compiling slower. In seconds, fastest run / median of 7 to 9 runs:

| `mix compile`      | A Phoenix app, about 1,200 files: without | with        | A generated project, 2,000 files: without | with        |
| ------------------ | ----------------------------------------- | ----------- | ----------------------------------------- | ----------- |
| Everything         | 11.3 / 13.5                               | 11.2 / 13.0 | 7.3 / 8.6                                 | 7.9 / 9.5   |
| One file changed   | 1.95 / 2.69                               | 2.15 / 2.66 | 0.57 / 0.66                               | 0.88 / 1.05 |
| Nothing to compile | 1.02 / 1.21                               | 1.14 / 1.57 | 0.46 / 0.50                               | 0.74 / 0.85 |

Measured on 2026-12-23 with Elixir 1.20.5 and OTP 29.2 on an Apple M5 Max (18 cores) that was busy with other
work, so differences of a few percent are noise.

- A full compile takes 5 to 9% more CPU time. On 18 cores that did not show in the Phoenix app's time; the
  generated project, which is little but calls, took about 10% longer, and 11% longer with 4 schedulers, as
  on a CI runner (20.9 to 23.2 seconds). The aim is under 5%, and this is not there yet.
- Every other `mix compile` takes 0.1 to 0.4 seconds more, by the number of files, and about 1 second more
  CPU time. It checks all calls each time, also when nothing was compiled, so that a changed baseline, config
  or tag is never missed.
- `mix debt_ceiling --check` took 1.0 / 1.3 seconds in the generated project when nothing was left to compile.
- After an upgrade of this package, run `mix compile --force` once: Mix does not compile the project again by
  itself, and the calls that another version recorded are not counted. Until then each compile says so.
  `mix debt_ceiling` does it by itself, for the environment it runs in.
- Production pays nothing: neither is there.

`mix help compile.debt_ceiling` has the setup and every message.

## Baseline files

Each ceiling rule has `.debt_ceiling/<rule>.txt`, committed with the code:

```
# rule: config_reads
# version: 1
lib/my_app/billing.ex	3
lib/my_app/mailer.ex	1
```

Two header lines, then one sorted line per file: the path, a tab, the count. The total is the sum of the
rows, so there is no total line for two branches to conflict on. A rule at zero keeps a header-only file:
zero debt is not the same as no baseline. Rows changed by two branches merge like any text; if they
conflict, run `mix debt_ceiling.update` and commit the result (`--base` in CI still guards it).

A local run writes the baselines; commit them with the change that moved the count. Under `--check`, a
fall that was not committed and a missing baseline both fail, so a branch cannot delete a baseline and
let the next branch seed a higher one.

## CI and `--base`

Run the check on pull requests against the base branch. The [installer](#installation) writes a workflow like
this one:

```yaml
on:
  pull_request:
  push:
    branches: [main]

jobs:
  debt:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: "1.18"
          otp-version: "27"
      - run: mix deps.get
      - run: mix debt_ceiling --check --base "origin/$BASE"
        if: github.event_name == 'pull_request'
        env:
          BASE: ${{ github.base_ref }}
      - run: mix debt_ceiling --check
        if: github.event_name != 'pull_request'
```

With a merge queue, add `merge_group:` under `on:`; it gets the second check, as a push does.

A rule on [debt tags](#debt-tags) or a [source of your own](#custom-sources) compiles the project first.

This repository checks itself the same way: see its
[`.debt_ceiling.exs`](https://github.com/bglusman/debt_ceiling/blob/main/.debt_ceiling.exs) and
[CI workflow](https://github.com/bglusman/debt_ceiling/blob/main/.github/workflows/ci.yml).

`--check` alone compares the counts with the committed baselines, which the branch itself can raise.
`--base` also compares them with the baselines committed on the base side, so a raised baseline cannot
hide a rise, and lists the rules that are new, removed, changed, or configured on the base side without a
baseline there.

The base side is chosen like this:

- On a pull request, `actions/checkout` checks out GitHub's merge ref (the PR merged into the current
  base). When HEAD's first parent is `REF`'s commit, that commit is the base side.
- Otherwise (locally, or when the base branch moved after the merge ref was built) the base side is the
  merge base of `REF` and HEAD, and the report notes when the branch is behind `REF`.

The base commit must be in the clone: use `fetch-depth: 0` (or enough history for the merge base).
Without it the run stops with "Cannot find the merge base of REF and HEAD; fetch more history
(fetch-depth: 0) or check the ref."

`scope: :changed` uses the files the branch changed: the PR's commits on a merge ref, and locally also
uncommitted and untracked files.

## Git and platforms

`--base` and ledger rules run git. If `git` is not on the `PATH`, set the executable (a name or a path) in
`config/config.exs`:

```elixir
config :debt_ceiling, git_executable: "/opt/bin/git"
```

Git commands whose output is parsed as data (reading a base side's files, listing changed and
untracked files) run git through a POSIX `sh`, to discard its stderr; worktree paths are resolved
with `sh` too. Every other git call runs `git` directly. So Windows is not supported in 0.1.

The package writes under `.debt_ceiling/` (baselines), `_build/debt_ceiling/` (the ledger cache, pruned
of files older than 30 days, and temporary worktrees), `_build/<env>/debt_ceiling/` (the debt tag
compiler's records and caches) and, where you ask with `--out PATH`, that path. While a ledger base side
is computed, git itself registers the temporary worktree under `.git/worktrees/`; it is removed
afterwards. The package makes no network calls.

## License

MIT; see `LICENSE`.
