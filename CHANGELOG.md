# Changelog

This is the Elixir package. The Ruby gem of the same name has its own history on the
[master branch](https://github.com/bglusman/debt_ceiling/tree/master).

## 0.1.0-alpha.1 (unreleased)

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
- The JSON report has `reasons` for each rule, `base` next to `base_total`, `data.deadline` for a tag's
  deadline, and a boolean `data.overdue`. A finding has a `violation` field, which the `signal` policy reads.
- The README is short; the guides in `guides/` hold the rest.

### Known limits

- Windows is not supported.
- There is no pull request comment yet; the report is for the terminal and JSON.
- The Credo adapter, the structure pack (runtime cycles, fixed-shape maps) and hotspots are planned.
  `packs:` is read, but no pack ships, so any pack name is an error.
- The tracer does not see `apply/3` (even with literal arguments), `Function.capture/3`, or
  `Module.create/3` unless it is given `__ENV__` in the compiling process. See
  [What is not counted](guides/debt-tags.md#what-is-not-counted).
- Calls in `.exs` files and in Erlang modules are not counted by debt tags.
- Until 0.1.0, anything may change: config keys, the baseline format, the JSON report, and the modules,
  `DebtCeiling.Source` included.
