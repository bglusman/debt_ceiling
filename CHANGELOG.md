# Changelog

## 0.1.0-alpha.2 (unreleased)

### Upgrading from alpha.1

Run `mix debt_ceiling.update` once, read the diff of `.debt_ceiling/` and commit it. Counts can move:

- A debt tag no longer counts as one of its own calls, so each tagged function's total falls by one. An
  alpha.1 file is read as if it already had, so a new call in the same pull request still shows as a rise.
- `{:call, Module, :fun}` also counts `apply(Module, :fun, [a, b])`, `Function.capture(Module, :fun, 2)` and
  `defdelegate fun(a, b), to: Module`. Debt tags count such an `apply/3` and `Function.capture/3` too.
- `__MODULE__` in a `{:match, quote(...)}` pattern matched anything. It now matches the enclosing module only.
- Maps in a match pattern match as in Elixir: `%{}` is any map, not only an empty one.

`--check` is stricter: the committed file must be the count. It fails for a `tier: :reviewed` rule that rose
over the committed file (`uncommitted_rise`), and for rows that changed at the same total (`stale_baseline`).

alpha.1 cannot read a file with a debt tag's row in it any more, and says so, so upgrade everyone together.

### Added

- `allow_rise: [to: 24, reason: "..."]` on a hard ceiling rule: against the base branch, a rise up to `to` is
  a `REVIEW` instead of a `FAIL`, so an agreed rise no longer needs a looser tier. `--base` shows who added it.
- `pattern:` takes a list of patterns, and `except:` leaves out what a pattern matches and everything inside
  it: `except: {:match, quote(do: Application.get_env(_, __MODULE__))}`.
- `...` as the last argument of a match pattern stands for the rest of the arguments.
- `DebtCeiling.Finding` has a `count` (default 1), for a source that measures, such as lines over a limit.
- `allowed_in:` and `exempt_marker:` work with every source that reads files; a custom source does nothing for
  them. `DebtCeiling.Context.read_file/2` and `parse_file/3` read and parse a file, with errors that name it.
- The custom sources guide says how to keep sources in a small Mix project of their own, so that a run does
  not compile the app.
- JSON: `count` on findings, `allow_rise` on rules, `raised_allowances` under `lifecycle`, and the two new
  `reasons`.

### Changed

- The rules of a run share the files they list, read and parse, within a bound. A parse is kept only for the
  rules that run after the one that made it, and never more than 40 MB of source's worth at once (a parse
  is about 16 times its source in memory); past that a file is parsed again, which is slower and never
  wrong. A rule that runs alone keeps nothing. Measured on Elixir 1.20 on a laptop: 25 rules over 1,200 files
  took 4.9 s and 280 MB instead of 15.6 s and 150 MB without sharing. A generated project of 6,000 files
  (94 MB of source) with 3 rules took 15 s and 2.8 GB, and with 10 rules 23 s and 2.8 GB, where an unbounded
  table took 4.1 GB and 3.3 GB, and no sharing 62 s and 2.0 GB for the 3 rules. One rule alone took 13 s and
  2.3 GB (1.9 GB without sharing, which read the files one at a time; the files are now read by eight
  processes at once).
- A `message:` with several lines is printed as those lines.
- The docs now say which Elixir versions do not tell the tracer of an `apply/3` that a macro writes: 1.18.0 to
  1.18.3, not all of 1.18 (found by running the fixture on each release; 1.18.4 and later report it).
- `exempt_marker:` means the same for every source, in one module: a marker in a comment after code exempts
  that line, in a comment alone on its line the next one too. The regex source used to exempt the line after
  any line with the marker and no match, and a custom source the line after one whose marker had no letter or
  digit before it, so a `) # marker` hid the next line; they no longer do. A file that is not Elixir is read
  for the comment starts of its extension (see the configuration guide). `exempt_marker:` also takes a regex,
  matched against the comment's text from its `#`: `~r/^#\s*trust:\s*\S/` requires a reason. A regex that
  matches an empty text is a config error, and a changed marker shows under `--base`.
- `allowed_in:` also drops findings whose own `file` is allowed, for a custom source that lists files itself.
- The output cannot hold a command for a CI. What came from a scanned file, a file name, a key, a tag or git
  was already on one line; now a `::` at the start of a line (after any white space) is printed as `\::`, `##[`
  as `#\#[`, and C1 controls, U+2028/2029 and bidi embeddings, overrides and isolates as escapes. The
  compiler's lines and the tasks' errors are escaped too, which left an ESC of a tag's reason raw before.
- The notes of an uncommitted fall or rise name the rows that changed.
- A module compiled with `debug_info: false` that calls `apply/3` or `Function.capture/3` fails a debt tag
  rule, as those calls cannot be read.
- The message for modules compiled with `debug_info: false` names each of them (up to ten), not the first only,
  so that a project mends them in one compile.
- The guides say that debt tags read the expanded code and a pattern rule the source: `apply(@mod, :f, args)` and
  an `unquote` count for tags and not for a pattern rule. The custom source examples read files with
  `DebtCeiling.Context.read_file/2`, not `File.stream!/1`, and the sidecar guide says that a `path:`
  dependency is resolved from the repository root.
- CI uses `actions/cache@v6` (v4 runs on a Node that GitHub is retiring).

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
