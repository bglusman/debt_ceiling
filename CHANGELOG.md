# Changelog

This is the Elixir package. The Ruby gem of the same name has its own history on the
[master branch](https://github.com/bglusman/debt_ceiling/tree/master).

## 0.1.0-alpha.1

First release.

- Policies: `ceiling` (a rule's total may fall but never rise, with baselines committed in
  `.debt_ceiling/`), `ledger` (findings compared one by one with the base branch) and `signal`.
- Sources: AST patterns, regular expressions, debt tags, and your own through the `DebtCeiling.Source`
  behaviour.
- Debt tags: declare debt with `@doc debt: [reason: ..., instead: ..., until: ...]`, or in the config for
  code you do not own. Each tagged function gets its own ceiling on its callers, and new calls warn when
  they are compiled. A missed `until:` is reported first, and fails the check only if you ask for it.
- Tasks: `mix debt_ceiling` (with `--check` and `--base` for CI), `mix debt_ceiling.update`,
  `mix debt_ceiling.report` (terminal or JSON) and `mix debt_ceiling.explain`.
- `mix igniter.install debt_ceiling` sets a project up: dependency, starter config, compiler and tracer,
  GitHub Actions workflow and first baselines.
- Elixir 1.17 to 1.20, with no runtime dependencies. Windows is not supported.
