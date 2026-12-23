# Changelog

## 0.1.0-alpha.2 (unreleased)

- Fix: in a `{:match, quote(...)}` pattern `__MODULE__` was read as a variable and matched anything, so
  `Application.get_env(_, __MODULE__)` also counted `Application.get_env(:shop, :other)`. It now matches
  `__MODULE__` and an alias that expands to the enclosing module; `__ENV__`, `__DIR__`, `__CALLER__` and
  `__STACKTRACE__` match themselves only, and `__MODULE__.Sub` in a pattern matches the module's child.
  Counts of a rule that has one of these in its pattern can fall: run `mix debt_ceiling.update`.
- Speed: the rules of a run share the directory listing, the text of each file and its AST (`Context.parse_file/3`
  keeps one parse for each file and options), and the pattern source works on its files in several processes.
  On a project of 1,200 files with 25 rules that read them, a run took 6.7 s instead of 23 s (a busy machine),
  and the counts of every rule were the same. The price is memory: the run keeps the ASTs it parsed until it
  ends, about 120 MB more at its peak there (peak resident size 148 MB to 272 MB). The base side of a ledger
  rule, another checkout, shares nothing with HEAD and lets go of what it read when its checkout is removed.
- `allowed_in:` and `exempt_marker:` are keys of every rule on a source that reads files (not debt tags):
  the runner takes the allowed files out of `ctx.files` and drops the findings on exempt lines, so a custom
  source does nothing for them. A source that lists the keys in `option_keys/0` (the pattern and regex
  sources) keeps them. `DebtCeiling.Context.read_file/2` and `parse_file/3` read and parse a file with the
  errors the pattern source gives (not valid UTF-8, cannot be read, does not parse: the file named, never a
  zero). `mix debt_ceiling.explain` shows the two keys.
- A pattern rule's `pattern:` can be a non-empty list of patterns: a node that two of them match is one
  finding, and its message names the pattern that matched. `except:` (a pattern or a list) leaves out
  the nodes it matches and everything inside them (`Application.get_env(_, __MODULE__)`, or `use Boundary,
  ...` and the modules in its `deps:`). `--base` lists a rule whose `pattern:` or `except:` changed as
  changed.
- A `{:call, Module, :fun}` pattern also counts `apply(Module, :fun, [a, b])` (also `Kernel.apply/3`,
  `:erlang.apply/3` and a pipe into it), `Function.capture(Module, :fun, 2)` and `defdelegate fun(a, b),
  to: Module` (with `as:`), which were easy ways round a rule. "Literal" is as for debt tags: module and
  function atoms after expansion, the arguments a list of known length or the capture's arity an integer.
  Counts of a call rule can rise where these are used: run `mix debt_ceiling.update` and look at the diff.
- In a match pattern a map matches as in Elixir (`%{}` any map, `%{a: _}` a map with that key; it was
  an exact comparison, so `%{}` matched only an empty map), and a last `...` stands for the rest of a list
  of arguments (it matched nothing before). `...` anywhere else is a config error.
- A finding has a `count` (default 1, a non-negative integer): what it adds to its key's row in a ceiling's
  baseline. A source that measures can use it (see the custom sources guide); a bad count is an error of the
  rule. JSON findings carry `count`, and a rise that lists findings says how many there are where that is not
  the row's count.
- A debt tag's own `(tag)` row now counts 0, not 1, so a total is the number of calls, and "(the tag counts
  as one)" is gone from messages and reports. The row still gives a tag nobody calls the ceiling 0: its first
  call is a rise, a tag that vanished is "gone" at 0 calls too, and `--check` asks for a committed row of a
  vanished tag to be dropped.
- The baseline file keeps a row with the count 0 when a finding with count 0 made it, and reads it back. The
  version stays 1. alpha.1 reads such a file as an error ("count must be a positive integer"), never as a pass.
- Upgrading from alpha.1: the `(tag)` rows of an alpha.1 file say 1, and are taken as 0 on both sides of a
  comparison, so a new call in the same pull request as the upgrade is a rise. The file itself falls by one per
  tag: `mix debt_ceiling --check` says "uncommitted fall" until `mix debt_ceiling` writes it again.
- `allow_rise: [to: 24, reason: "..."]` on a hard ceiling rule lands an agreed rise without loosening the rule
  for good: against the base branch, a rise with the rule's total at most `to` is a `REVIEW` instead of a
  `FAIL`, with a note, and above `to` it fails and says by how much. It excuses nothing else (not a rise over
  the committed baseline, an uncommitted fall, a missing baseline, an error or an overdue tag), and any
  other rule refuses it in the config. Under `--base` the report lists a rule whose `allow_rise:` is new or
  higher (`lifecycle.raised_allowances` in JSON), and says when the base branch's total has reached `to`.
  The compiler's line for a new call says that CI allows the rise when it is within `to`. JSON rules have
  `allow_rise` (`to`, `reason`, `applied`), and `mix debt_ceiling.explain` shows it.
- Debt tags count `apply(Mod, :fun, [args])`, `Kernel.apply/3`, `:erlang.apply/3` and
  `Function.capture(Mod, :fun, arity)` as calls when the module, the function and the argument list (or
  arity) are literal after expansion: aliases, `__MODULE__`, a pipe into `apply/3`. They have the same
  warnings, `strict:` and report lines as other calls. A module, function or list known only at runtime
  stays uncounted, as does code in a module body; on Elixir 1.18 an `apply/3` that a macro writes is
  missed unless its module has another one. The tracer reads the module's debug info for this, only in
  modules where such a call was seen; a module there compiled with `debug_info: false` fails the rule
  and says so. The record format is now 3: records written by an earlier build are recompiled once, and
  said to be missing until then.
- A call-record error that is not the tracer's bug (a module with no debug info) no longer says it is one.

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
