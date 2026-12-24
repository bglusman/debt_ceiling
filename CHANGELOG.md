# Changelog

## 0.1.0-alpha.2 (2026-12-24)

### Upgrading from alpha.1

Upgrade in a pull request that changes nothing else: the version, then `mix debt_ceiling.update`, and commit
`.debt_ceiling/`. Until then `--check` fails with an uncommitted fall. A call added in the same pull request
could go unnoticed. Counts can move:

- A debt tag no longer counts as one of its own calls, so each tagged function's total falls by one.
- `{:call, Module, :fun}` also counts `apply(Module, :fun, [a, b])`, `Function.capture(Module, :fun, 2)` and
  `defdelegate fun(a, b), to: Module`. Debt tags count such an `apply/3` and `Function.capture/3` too.
- `__MODULE__` in a `{:match, quote(...)}` pattern matched anything. It now matches the enclosing module only.
- Maps in a match pattern match as in Elixir: `%{}` is any map, not only an empty one.

A hard rule whose count rose this way fails `--check --base`, though nothing was added: the package counts
more. In that same pull request give each such rule `allow_rise: [to: <its new total>, reason: "alpha.2
counts more"]`; the run then says `REVIEW` and passes. Remove the line in the next pull request. As the
allowance would excuse a real rise made in the same pull request too, nothing else may change in it. A debt
tag rule is judged per tagged function: the rises of the functions that rose must add up to at most `to`
minus the base total, whatever falls elsewhere, and the failing note names that sum, so set `to` to the base
total plus it.

`--check` is stricter: the committed file must be the count. It fails for a `tier: :reviewed` rule that rose
over the committed file (`uncommitted_rise`), and for rows that changed at the same total (`stale_baseline`).

alpha.1 cannot read a file with a debt tag's row in it any more, and says so, so upgrade everyone together.
Compile records and caches of an older build are not read: the next compile or run counts the files again.

### Added

- `allow_rise: [to: 24, reason: "..."]` on a hard ceiling rule: against the base branch, a rise up to `to` is
  a `REVIEW` instead of a `FAIL`, so an agreed rise no longer needs a looser tier. `--base` shows who added it,
  and lists every rule whose allowance still has room, with what is left, on every run: the room stays open
  to every pull request until the line is deleted. For a rule with groups only a rise of the total is
  covered, never a call moved from one group to another, and the groups' rises together must fit in `to`
  minus the base total.
- `pattern:` takes a list of patterns, and `except:` leaves out what a pattern matches and everything inside
  it: `except: {:match, quote(do: Application.get_env(_, __MODULE__))}`.
- `...` as the last argument of a match pattern stands for the rest of the arguments.
- `DebtCeiling.Finding` has a `count` (default 1), for a source that measures, such as lines over a limit.
- `allowed_in:` and `exempt_marker:` work with every source that reads files; a custom source does nothing for
  them. `DebtCeiling.Context.read_file/2` and `parse_file/3` read and parse a file, with errors that name it.
- The custom sources guide says how to keep sources in a small Mix project of their own, so that a run does
  not compile the app.
- JSON: `count` on findings, `allow_rise` on rules (`applied` is true only when the allowance is why a rise
  did not fail; `left` is the room under `to`), `raised_allowances` under `lifecycle`, and the two new
  `reasons`.

### Changed

- The rules of a run share the files they list, read and parse: 25 rules over 1,200 files took 4.9 s instead
  of 15.6 s, and 280 MB of memory instead of 150 MB. At most 40 MB of source stays parsed at once.
- `exempt_marker:` means the same for every source: a marker in a comment after code exempts that line, and
  one in a comment alone on its line exempts the next line too. The regex source used to exempt the next line
  in more cases. It also takes a regex, matched against the comment from its `#`, so that a marker can need a
  reason: `~r/^#\s*trust:\s*\S/`.
- Nothing in the output can be read as a command by GitHub Actions: a `::` that starts a line and a `##[` are
  escaped, and so are all control characters and those that reorder text.
- A `message:` with several lines is printed as those lines.
- The notes of an uncommitted fall or rise name the rows that fell or rose, and their advice works in the mode
  it is printed in. `mix help` of each task says what it does now.
- A module compiled with `debug_info: false` that calls `apply/3` or `Function.capture/3` fails a debt tag
  rule, as those calls cannot be read.

## 0.1.0-alpha.1 (2026-12-23)

First release.

- Policies: `ceiling` (a rule's total may fall but never rise, with baselines committed in
  `.debt_ceiling/`), `ledger` (findings compared one by one with the base branch) and `signal`.
- Sources: AST patterns, regular expressions, debt tags, and your own through the `DebtCeiling.Source`
  behaviour.
- Debt tags: declare debt with `@doc debt: [reason: ..., instead: ..., until: ...]`, or in the config for
  code you do not own. Each tagged function gets its own ceiling on its callers, and new calls warn when
  they are compiled. A missed `until:` is reported first, and fails the check only if you ask for it.
- Tasks: `mix debt_ceiling` (with `--check` and `--base` for CI), `mix debt_ceiling.update`,
  `mix debt_ceiling.report` (terminal or JSON, with `--rule` and `--today`) and `mix debt_ceiling.explain`.
- `mix igniter.install debt_ceiling` sets a project up: dependency, starter config, compiler and tracer,
  GitHub Actions workflow and first baselines.
- Elixir 1.17 to 1.20, with no runtime dependencies.
- The top-level config key `strict: true` makes every debt tag strict; a tag's own `strict:` wins.
- A failing rule says what to do: a debt tag group names its reason and what to use instead, and a rise
  ends with how to land an agreed one. Under `--base` the report lists changed `deadlines:`, `debt_tags:`
  and `strict:`. A call in a template shows the template's file and line.
- The JSON report (`"schema": 1`) gives each rule its `reasons`, each group a `base` of `known`, `missing`
  or `unknown` next to `base_total`, and each finding a `violation` field, which the `signal` policy reads.
- A count that cannot be made is an error and never a zero: an unreadable directory, a regex that gives
  up on a file, a configured path or all default paths that do not exist, and a debt tag record that
  lost its `.beam` file (the next compile counts the file again).
- `apps_path:` of an umbrella is followed; a symlink to a directory already walked is not followed;
  `exclude: nil` means none.
- A `compile.elixir` run on its own, such as a code reloader makes, is not judged; the next `mix compile` is.
- Guides in `guides/` for configuration, debt tags, custom sources and CI.

### Known limits

- Windows is not supported.
- There is no pull request comment yet; the report is for the terminal and JSON.
- The Credo adapter, the structure pack (runtime cycles, fixed-shape maps) and hotspots are planned.
  `packs:` is read, but no pack ships, so any pack name is an error.
- The tracer does not see an `apply/3` or `Function.capture/3` with a runtime module, function or argument
  list, or `Module.create/3` unless it is given `__ENV__` in the compiling process. See
  [What is not counted](guides/debt-tags.md#what-is-not-counted).
- Calls in `.exs` files and in Erlang modules are not counted by debt tags.
- Until 0.1.0, anything may change: config keys, the baseline format, the JSON report, and the modules,
  `DebtCeiling.Source` included.
