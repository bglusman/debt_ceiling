# Configuration

This guide covers installing the package, the `.debt_ceiling.exs` file, the kinds of rule, what a
violation does, and the baseline files. Debt tags have their [own guide](debt-tags.md), custom sources
[too](custom-sources.md), and the commands and CI are in [Continuous integration](ci.md).

## Installation

```
mix igniter.install debt_ceiling
```

This needs [Igniter](https://hexdocs.pm/igniter): if you do not have it, run
`mix archive.install hex igniter_new` first. It shows what it will change and asks before it writes:

- the dependency, in `:dev` and `:test` only;
- `.debt_ceiling.exs`, with a few rules to start from: calls of code you [tag as debt](debt-tags.md),
  config reads, `Process.sleep`, `String.to_atom`, leftover `IO.inspect` and `dbg`, TODOs;
- the compiler and tracer that the debt tag rule needs, next to the compilers and tracers your `mix.exs`
  has (in an umbrella, each app's). Where that has to be done by hand, or `docs:` in `elixirc_options` is
  false or computed, the rule is commented out and the installer says why;
- `.github/workflows/debt_ceiling.yml`, which checks pull requests and pushes to `main` or `master`, if the
  project has a `.github` directory (`--ci` writes it anyway, `--no-ci` does not).

Then it counts today's debt into `.debt_ceiling/`, or says what to run if the dependency is not installed
in `:dev`. Commit all of it. It leaves an existing config or workflow alone, and a second run changes
nothing. In an umbrella, run it at the root. `--dry-run` and `--yes` are Igniter's; see
`mix help debt_ceiling.install`.

If `mix deps.compile` then fails on `Mix.Tasks.PhoenixLiveView.Upgrade`, which can follow any
`mix igniter.install` in a Phoenix project, run `mix deps.compile phoenix_live_view --force` once.

By hand: add the dependency, write a [config](#the-config-file), run `mix debt_ceiling` and commit what it
writes.

```elixir
def deps do
  [
    {:debt_ceiling, "~> 0.1.0-alpha.2", only: [:dev, :test], runtime: false}
  ]
end
```

It needs Elixir 1.17 or later and has no runtime dependencies (Igniter is optional, for the installer
only). CI tests Elixir 1.17, 1.18, 1.19 and 1.20.

## The config file

The config lives in `.debt_ceiling.exs` at the project root (the umbrella root in an umbrella). It is
evaluated as Elixir and returns a keyword list. Without it every task stops with an error. A minimal
config:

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
`Updated .debt_ceiling/config_reads.txt (none -> 14). Commit this change.` (the number is what your
project has). Commit the file. From then on the count may fall, never rise.

### Top-level keys

| Key          | Default                                         | Meaning                                                                                                                                                                       |
| ------------ | ----------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `paths:`     | `["lib"]`, or every `apps/*/lib` in an umbrella | Directories (searched recursively) and single files the rules read.                                                                                                          |
| `exclude:`   | `[]`                                            | Entries without glob characters (`*?[{`) are directory prefixes; anything else is a glob matched against the path from the project root.                                      |
| `rules:`     | `[]`                                            | The rules, by name.                                                                                                                                                           |
| `packs:`     | `[]`                                            | Planned: no pack ships in 0.1.                                                                                                                                                |
| `strict:`    | `false`                                         | `true` lets a new call of any tagged code fail a compile, as if every tag had `strict: true`. A tag's own `strict:` wins. See [Warnings](debt-tags.md#warnings).              |
| `debt_tags:` | `[]`                                            | Tags for code the project cannot edit (see [Debt tags](debt-tags.md)).                                                                                                        |
| `deadlines:` | `[on_due: :warn]`                               | `[on_due: :fail]` fails the run for overdue debt tags (see [Deadlines](debt-tags.md#deadlines)).                                                                              |

Paths and excludes are relative to the project root and normalized (`./lib`, `lib/` and `lib` are the
same); an absolute path, or one with a `..` segment, is a config error. Dot files and dot directories are
skipped when a directory is walked. With `paths: ["."]`, the root's `deps/` and `_build/` are skipped too.
`exclude: nil` means no excludes. Any other bad value, and text that is not valid UTF-8 in `paths:`,
`exclude:` or `allowed_in:`, is a config error, never a crash. An unknown key, in the config or in
a rule, is an error naming the known ones, and so is a key given twice.

A path you name in `paths:` (top-level or a rule's) that does not exist is an error of the rule (see
[Tiers](#tiers)), `configured path <path> does not exist`, so a typo or a renamed directory is never
counted as a fall to zero. A directory that cannot be read is an error that names it, for every kind of
source and in the compiler; it is never counted as no files:

```
FAIL reads: error
  error: cannot read lib/locked: permission denied, so the files in it cannot be counted
```

A symlink to a directory that was already walked is not followed, so a file that two links reach counts
once, and a cycle is no loop.

The default paths are `lib`, or in an umbrella `<apps_path>/*/lib`, where `<apps_path>` is the umbrella's
`apps_path:` in `mix.exs`. A project whose `mix.exs` sets no `apps_path:` is not an umbrella, and has `lib`
whatever an `apps/` directory holds (`apps` is looked at only where there is no `mix.exs` to read). A rule fails when none of its default paths exists, so
renaming `lib` to `src` is not a fall to zero (`--check --base` fails it on the pull request):

```
FAIL reads: error
  error: none of the default paths exists (lib): set paths: in .debt_ceiling.exs
```

(An umbrella says `(apps/*/lib)`, with its own apps directory.)

An umbrella app without a `lib` directory beside others that have one is fine. In the project itself Mix
gives the value of `apps_path:`, computed or not. On the base side, under `--base`, only the text of
`mix.exs` is read: a value that is not a string there, or a `mix.exs` that is not Elixir, is an error that
tells you to set `paths:`. A compile inside one app of an umbrella knows the apps directory from where the
app is.

### Rules

A rule is a name and a keyword list. The name becomes the baseline file's name, so it is made of ASCII
letters, digits, `_`, `.` and `-`, does not start with `.` or `-`, and appears once in `rules:`. Two names
may not differ only in case (`alpha` and `Alpha` would share a file on macOS and Windows).

Keys every rule takes:

- `source:` - `:pattern`, `:regex`, `:debt_tags`, or a module implementing `DebtCeiling.Source`. A rule
  with `pattern:` and no `source:` is a pattern rule, and one with `regex:` is a regex rule.
- `policy:` - `:ceiling` (the default for the built-in sources), `:ledger` or `:signal`. See
  [Policies](#policies). The pattern and regex sources take `:ceiling` and `:ledger`.
- `tier:` - what a violation does. See [Tiers](#tiers).
- `paths:` - replaces the top-level `paths:` for this rule (`paths: []` selects nothing).
- `exclude:` - added to the top-level `exclude:`.
- `message:` - what to do about a violation; printed under a rule that rose (or, for a ledger, has new
  findings).
- `allowed_in:` and `exempt_marker:` - for a source that reads files: files (exact paths or globs) where
  nothing is counted, and a marker that exempts a line (see [Exempt lines](#exempt-lines)). The pattern
  source reads them itself, the regex source reads `exempt_marker:` through the runner, and for a source of
  your own the runner applies both (see [Custom sources](custom-sources.md)). Debt tag rules refuse them.

Ledger rules also take `scope:` and `count_changed:` (see [Policies](#policies)); other policies refuse
them. A ceiling rule can take `group_by:`, a key column number, so that each value of that column gets its
own ceiling. It is experimental: the debt tag rule uses it, and it may change. A hard ceiling rule can also
take `allow_rise: [to: 24, reason: "..."]` for a rise that the team agreed to (see
[When the team agrees to a rise](ci.md#when-the-team-agrees-to-a-rise)); any other rule refuses it.

### Pattern rules

A pattern rule counts occurrences of a pattern in `.ex` and `.exs` files, on the AST only: nothing is
compiled, and aliases and imports are resolved.

```elixir
[
  rules: [
    # Remote calls (also piped calls, with or without parentheses, and captures). Give one function
    # name, a list, or :any, and optionally an arity. `apply(M, :f, [a])`, `Function.capture(M, :f, 1)`
    # and `defdelegate f(a), to: M` count as calls of `M.f/1` too, when module and function are
    # literals and the arguments a list of known length (see below).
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
    # `%{}` matches any map and `%{a: _}` any map with that key; a last `...` is the rest of a list of
    # arguments (`Repo.query(...)`); `__MODULE__` is the enclosing module (or an alias of it), and
    # `__ENV__`, `__DIR__`, `__CALLER__` and `__STACKTRACE__` match only themselves.
    process_dictionary: [
      pattern: {:match, quote(do: Process.put(_, _))},
      exempt_marker: "debt_ceiling:ok",
      message: "Keep state in a process, not the process dictionary."
    ],
    # Several patterns in one rule, and what is not counted.
    config_reads_elsewhere: [
      pattern: [{:call, Application, [:get_env, :fetch_env]}, {:call, System, :get_env}],
      except: {:match, quote(do: Application.get_env(_, __MODULE__))}
    ]
  ]
]
```

Options:

- `pattern:` (required) - one of the forms above, or a non-empty list of them. A node that two of them
  match is one finding, and a finding's message, unless the rule has `message:`, names the pattern or
  patterns that matched it. `mix debt_ceiling.explain` lists them all.
- `except:` - a pattern (or a list of them) that is not counted: a node it matches is left out, and so is
  everything inside that node. `Application.get_env(_, __MODULE__)` excepted from a rule on
  `Application.get_env/2` leaves a module's own key alone, and `use Boundary, ...` excepted from a rule on
  `{:module, M}` leaves the `deps: [M]` inside it. A node that only encloses an excepted one is still
  counted. Adding or widening an `except:` changes the rule, so `--base` lists it as changed, as it does
  an `allowed_in:`.
- `allowed_in:` - files (exact paths or globs) where nothing is counted, such as the one module allowed to
  read config.
- `exempt_marker:` - see [Exempt lines](#exempt-lines).

A call that goes round the rule is counted: `apply(MyApp.Config, :get, [key])` (also `Kernel.apply/3`,
`:erlang.apply/3` and `x |> apply(:get, [key])`), `Function.capture(MyApp.Config, :get, 1)` and
`defdelegate get(key), to: MyApp.Config` (`as: :fetch` for another name) are calls of
`MyApp.Config.get/1`. The module and the function must be written as an alias, `__MODULE__` or an atom, and
the arguments as a list of known length, whose elements may be anything, or the arity an integer. A module
or function in a variable, a module attribute (`apply(@mod, :f, args)`) or an `unquote`, and `apply(Mod, :f,
[a | rest])`, cannot be seen by a pattern rule, which reads the source before it is expanded.
[Debt tags](debt-tags.md) (its apply/3 section) read the expanded code, so they do count an attribute
or an `unquote` that expands to an atom. Unlike debt tags, a pattern rule counts these calls in module-body
code too. A `defdelegate` is counted as a call from
the function it defines; with a default argument it counts at each arity.

Calls and structs inside typespecs do not count. An unqualified call counts when its module is imported
and the import's `only:`/`except:` allow it (with `:any`, only when `only:` names it).

### Regex rules

A regex rule counts matches of a regular expression in any text file, one finding per match.

```elixir
[
  rules: [
    todos: [source: :regex, regex: ~r/\bTODO\b/, glob: "**/*.{ex,exs}"],
    sql_strings: [
      source: :regex,
      regex: "SELECT .* FROM",
      paths: ["lib"],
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
- `exempt_marker:` - see [Exempt lines](#exempt-lines). The regex reads any file, so the marker is looked
  for in comments by the file's extension, not by parsing.

A file with a NUL byte in its first 8 KB is skipped as binary. A file that is not valid UTF-8 fails a
unicode regex's rule (a string regex, or one with the `u` flag) rather than counting as zero; a regex
without `u` reads it as bytes. Narrow `glob:` to leave such files out. A regex that hits the match limit
of the regular expression engine on a file is an error that names the file ("the regex gave up on this file"), never a zero. Simplify the
regex or exclude the file.

### Exempt lines

`exempt_marker:` means the same for every source that reads files. A finding is exempt when its line has a
comment with the marker after code (that line is exempt), or when it is on a comment alone on its line
(that line and the next one are exempt). The marker is a text that the comment contains, or a regex that the
comment's text matches, from its `#` on, so that a project can require a reason:

```elixir
exempt_marker: ~r/^#\s*trust:\s*\S/
```

`x() # trust: reviewed 2026-12` is exempt; `x() # trust:` and `x() # trust` are not. A regex that matches
an empty text is a config error (it would exempt every comment), and changing the marker changes the rule,
so `--base` lists it.

The comments are found by the file's kind, without parsing any file but Elixir:

- In an `.ex` or `.exs` file they are the parser's comments, so a `#` in a string or a heredoc is not one. A
  file that does not parse is read as text, with `#` for a comment.
- In another file (the regex source reads any) the comment starts are those of its extension: `#` for
  Ruby, Python, shell, YAML and TOML files, `//`, `/*` and a line's first `*` for C-like languages, `--` for
  SQL, `<!--` for HTML, XML and Markdown, `%` for Erlang and LaTeX. A file of no kind known takes `#`, `//`,
  `--`, `/*` and `<!--`. The comment's text runs to the end of the line, from the start that has the marker
  after it. A comment start inside a string (`"a // b"`) is taken for one, so a marker after it exempts the
  line; the later lines of a block comment count as comments only where they start with `*`.

A finding with no line is never exempt, nor is one in a file that cannot be read.

### Your own sources

A rule can name a module of your own with `source:`. See [Custom sources](custom-sources.md).

## Policies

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
- **signal** - for sources that judge each finding themselves (a threshold, a date): a finding with
  `violation: true` is a violation. No built-in source produces signals in 0.1 (hotspots are planned).
  See [A signal source](custom-sources.md#a-signal-source).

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

## Tiers

- `:hard` - a violation fails the run (exit 1). The default for ceiling rules.
- `:reviewed` - a violation passes but is listed as `REVIEW` for the reviewer.
- `:advisory` - a violation is reported only. The default for ledger and signal rules.

A source that fails (an unreadable file or directory, a missing configured path) is an error, never a
count of zero: a failure of a hard rule, and `REVIEW` for any other, advisory ones too. A project that
does not compile fails the run whatever the tier. A baseline with merge conflict markers, or one that
does not parse, fails its rule whatever the tier (and so, under `--check`, does a file that is not the
count: see [The file is the count](ci.md#the-file-is-the-count)), and so does an overdue debt tag with
[`on_due: :fail`](debt-tags.md#deadlines).

To land a rise that the team agreed to without loosening a hard rule for good, give it an `allow_rise:`;
see [When the team agrees to a rise](ci.md#when-the-team-agrees-to-a-rise). The room up to `to` is
open to every pull request until the line is deleted.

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

When you delete or rename a rule, delete its `.debt_ceiling/<rule>.txt` in the same change. Nothing else
removes it.
