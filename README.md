Looking for the Ruby gem? See the [master branch](https://github.com/bglusman/debt_ceiling/tree/master).

# DebtCeiling

[![CI](https://github.com/bglusman/debt_ceiling/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/bglusman/debt_ceiling/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/debt_ceiling.svg)](https://hex.pm/packages/debt_ceiling)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/debt_ceiling)

`debt_ceiling` is a ratchet for technical debt. You name a kind of debt. It counts what the project has
today into a small file that you commit. From then on CI fails when the count goes up. Nobody has to fix
the old cases first, and when someone fixes one, the lower count becomes the new ceiling.

```elixir
# .debt_ceiling.exs
[
  rules: [
    config_reads: [
      pattern: {:call, Application, [:get_env, :fetch_env!]},
      allowed_in: ["lib/my_app/settings.ex"],
      message: "Read config through MyApp.Settings."
    ]
  ]
]
```

```
$ mix debt_ceiling --check
FAIL config_reads: 2 (baseline 1)
  lib/my_app/billing.ex: 0 -> 1 (line 2)
  note: rose from 1 to 2 against the committed baseline
  Read config through MyApp.Settings.

Remove what was added. If the rise is agreed, mix help debt_ceiling.update says how to land it.
```

It counts patterns in the code, regular expressions, and calls of functions you tag as debt with
`@doc debt: [reason: "...", instead: "..."]`.

## Why not...

- **a Credo check, or grep in CI?** Those are all or nothing: you fix or silence every old case before you
  can turn the rule on. Here the old cases are counted, and only one more fails.
- **`mix credo diff`?** It shows the issues that are new since a git ref. It keeps no count, so nothing
  records the progress, and it sees only what Credo checks.
- **`@deprecated`?** It warns at every existing call at once, which breaks `--warnings-as-errors` the day
  you add it. A debt tag warns about new calls only.
- **`mix xref graph --fail-above N`, or a Dialyzer ignore file?** You keep the number or the list by hand.
  Here a fall lowers the ceiling by itself, and CI refuses a rise even if the branch edits the baseline.

## Install

```
mix igniter.install debt_ceiling
```

This needs [Igniter](https://hexdocs.pm/igniter) (`mix archive.install hex igniter_new` if you do not
have it). It shows what it will change and asks before it writes: the dependency, a starter
`.debt_ceiling.exs`, the compiler and tracer for debt tags, a GitHub Actions workflow, and the first
baselines. Commit all of it. By hand, or for what it does in detail, see
[Installation](guides/configuration.md#installation).

It needs Elixir 1.17 or later and has no runtime dependencies. CI tests Elixir 1.17 to 1.20.

## Your first rule

1. Write the config above to `.debt_ceiling.exs` in the project root.
2. Run `mix debt_ceiling`. It counts the calls and writes `.debt_ceiling/config_reads.txt`:
   `Updated .debt_ceiling/config_reads.txt (none -> 1). Commit this change.`
3. Commit that file. From now on the count may fall, never rise.
4. In CI run `mix debt_ceiling --check --base "origin/$BASE"` on pull requests. The installer writes the
   workflow; see [Continuous integration](guides/ci.md#continuous-integration).

When someone removes a call, the next local `mix debt_ceiling` writes the lower count. Commit it with
the change. A rule is a pattern, a regular expression or a [source of your own](guides/custom-sources.md);
see [Configuration](guides/configuration.md) for all of them.

## Your first debt tag

Tag the code that is debt, where it is:

```elixir
@doc debt: [reason: "pricing v1", instead: "MyApp.Pricing.quote/2", until: ~D[2027-06-30]]
def compute(product, market), do: ...
```

Add `debt_calls: [source: :debt_tags]` to `rules:` and run `mix debt_ceiling`. Each tagged function now
has a ceiling on its callers. When someone adds a call, the compiler says so at once:

```
debt: MyApp.Cart.price/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
  Use MyApp.Pricing.quote/2. This raises its ceiling 2 -> 3; CI refuses the rise.
```

The installer sets up the compiler and tracer that this needs. By hand, and for the limits (what is not
counted, deadlines, umbrellas, the cost of compiling), see the [debt tags guide](guides/debt-tags.md).

## Tiers

A rule's `tier:` says what a violation does: `:hard` fails the run (the default for ceiling rules),
`:reviewed` passes but is listed as `REVIEW` for the reviewer, `:advisory` is only reported. A count that
could not be made (an unreadable file, a missing path) is an error, never a zero.

When the team agrees to a rise on a hard ceiling rule, `allow_rise: [to: 120, reason: "..."]` turns a rise
against the base branch into `REVIEW` while the rule's total stays at or below `to`; above it, the run still
fails. The room up to `to` stays open to every pull request until the line is deleted, and every `--base`
run lists it. See the [CI guide](guides/ci.md).

## Guides

- [Configuration](guides/configuration.md): install, config keys, pattern and regex rules, policies,
  tiers and baseline files.
- [Debt tags](guides/debt-tags.md): setup, what is counted and what is not, warnings, deadlines, cost.
- [Custom sources](guides/custom-sources.md): write your own `DebtCeiling.Source`.
- [Continuous integration](guides/ci.md): commands, `--base`, the workflow, JSON, git and platforms.

## Status

This is an alpha. Until 0.1.0 anything may change: config keys, the baseline format, the JSON report, and
the modules, `DebtCeiling.Source` included. The [changelog](CHANGELOG.md) says what did.

Version 0.1 is the engine: the ratchet, pattern and regex rules, debt tags, the `ceiling`, `ledger` and
`signal` policies, `--base` comparison for CI, and terminal and JSON reports. Planned, not in 0.1 yet: a
Credo adapter, a structure pack (runtime cycles, fixed-shape maps) and hotspots (files by size and fix
commits), the Markdown report and the sticky PR comment. `packs:` is read, but no pack ships yet, so any
pack name is an error.

## Contributing

`mix test`, `mix format` and `mix debt_ceiling --check` must pass. Open an issue before a large change.
The design notes are in [docs/design.md](https://github.com/bglusman/debt_ceiling/blob/main/docs/design.md); this README and the guides are the authority
where they differ.

## License

MIT; see [LICENSE](https://github.com/bglusman/debt_ceiling/blob/main/LICENSE).
