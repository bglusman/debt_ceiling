# Continuous integration

This guide covers the commands, how to run the check in CI, the `--base` comparison, the JSON report, and
what the package needs from git and writes to disk.

## Continuous integration

Run the check on pull requests against the base branch. The [installer](configuration.md#installation)
writes `.github/workflows/debt_ceiling.yml`; by hand, put this there:

```yaml
name: Debt ceiling

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  debt:
    name: Debt ceiling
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

A rule on [debt tags](debt-tags.md) or a [source of your own](custom-sources.md) compiles the project
first. For a large app, a source of your own can live in a [small Mix project beside
it](custom-sources.md#a-mix-project-of-its-own) instead, and the two `mix` lines of the workflow become
`MIX_EXS=bin/debt_ceiling/mix.exs mix deps.get` and `MIX_EXS=bin/debt_ceiling/mix.exs mix debt_ceiling
--check` (cache `bin/debt_ceiling/_build` and `bin/debt_ceiling/deps` if you cache anything). Then the app
is never compiled, but debt tags cannot be counted in that run.

This repository checks itself the same way: see its
[`.debt_ceiling.exs`](https://github.com/bglusman/debt_ceiling/blob/main/.debt_ceiling.exs) and
[CI workflow](https://github.com/bglusman/debt_ceiling/blob/main/.github/workflows/ci.yml).

## What the base comparison adds

`--check` alone compares the counts with the committed baselines, which the branch itself can raise.
`--base` also compares them with the baselines committed on the base side, so a raised baseline cannot
hide a rise, and lists the rules that are new, removed, changed, or configured on the base side without a
baseline there, and those that now have an `allow_rise:` or a higher one. A pull request that changes `deadlines:`, `debt_tags:` or `strict:` shows the settings
that changed; that informs the reviewer and never fails by itself:

```
Changed settings (they apply to the rules on debt tags): strict
```

The ledger policy needs `--base`; see [Policies](configuration.md#policies).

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

## When the team agrees to a rise

`--base` in CI refuses a rise of a hard rule, even after `mix debt_ceiling.update` and a commit. To land
a rise that was agreed, give the rule an `allow_rise:` in the same pull request:

```elixir
config_reads: [
  pattern: ...,
  allow_rise: [to: 24, reason: "tenant migration, paid back in January"]
]
```

Run `mix debt_ceiling.update`, commit the baseline and the config. A rise of the total against the base
branch with the rule's total at most `to` is then a `REVIEW` instead of a `FAIL`, with a note that names
the base total, the new total, `to`, what is left and the reason; the check passes, and the report lists the
rule under "Rules that now allow a rise" for the reviewer. Above `to` it fails, and the note says by how
much.

For a rule with `group_by:` (every debt tag rule) it is the total that may rise. A call moved from one
group to another leaves the total as it was, and fails; and the groups' rises over their base totals,
added up, must fit in what the total may still rise (`to` minus the base total). Otherwise the rule fails,
and the note names the groups that rose.

`to` is a cap, not a one-time pass: several pull requests may use up the room, which is how a migration in
steps lands. That is also why **the room is open to every pull request until the line is deleted**. Any
unrelated pull request that adds a call below `to` passes as a `REVIEW` too. So every `--base` run lists
each rule whose allowance still allows something, with what is left and the reason, whether or not anything
rose in that pull request:

```
ok config_reads: 20 (baseline 20, base 20)
  note: allow_rise: room for 4 more (base 20, up to 24), open to every pull request until the line is deleted: tenant migration, paid back in January
```

The rule stays hard: unlike
`tier: :reviewed`, nothing else about it is loosened. Both keys are required (`to:` a positive integer,
`reason:` a text that is not blank), and the option is for hard ceiling rules only: another rule's rise is
never refused, or there is no ceiling.

What `allow_rise:` does not excuse: a rise over the committed baseline (in a plain run, `mix debt_ceiling`
refuses it until you run `mix debt_ceiling.update`), a fall nobody committed, a missing baseline, a rule
that could not be counted, and an overdue debt tag with `on_due: :fail`. The compiler's line for a new
call says that CI can accept the rise when the rule's new total is within `to`.

Take the option out when the migration is done, or when the base branch's total reaches `to`: the report
says that it allows nothing then. Nothing takes it out for you. Lowering it or removing it is not listed. For one line of code,
`exempt_marker:` does it without a rise.

## The file is the count

`--check` makes the committed file say what is counted, so that a reviewer reading the diff sees every rise.

- A rule on `tier: :reviewed` whose count rose over the committed file is a `FAIL` under `--check`
  ("uncommitted rise"), though a rise of a reviewed rule is otherwise only a `REVIEW`. A plain
  `mix debt_ceiling` prints `REVIEW`, exits 0, writes nothing and says the next step: run
  `mix debt_ceiling.update` and commit the file. Once it is committed, the rise against the base branch is a
  `REVIEW` with the change in the diff. A hard rule fails for a rise as it did; an advisory rule's rise
  still passes, since advisory means nobody is asked to act on it (its file then lags until someone
  runs `mix debt_ceiling.update`; a fall of an advisory rule fails as it did, as it is about the file).
- Rows that differ at the same total fail too, whatever the tier. A local run writes them, so what it
  writes and what `--check` accepts are the same. Only the stale file is a problem: the total did not rise.
- With a `group_by:` rule each group is judged the same way.

Two branches that each commit a rise or a fall add up in the file, which has one line for each key, so git
merges them without a conflict when they change rows that are not next to each other. Two cases are not
that:

- Both change rows next to each other (or the same row differently): git reports a conflict in the file.
  `mix debt_ceiling.update` replaces a file that has conflict markers with the counts, and the result is
  committed.
- Both make the same edit to the same row (two calls added in `lib/a.ex`, so `lib/a.ex 1` became `2` in
  both): git sees one change and merges it cleanly, the count is 3, and `--check` on the merged commit
  fails until someone runs `mix debt_ceiling.update` (for a rule that rose) or `mix debt_ceiling` (for a
  fall) and commits. That is the file saying it is not the count, and it was also the case before: a hard
  rule failed for it, and a reviewed rule passed with the stale file.

CI that checks a pull request's merge ref, or a merge queue, finds both before main does.

## What the report prints

A rule's `message:` may have several lines: the report prints them, indented under the rule, as does
`mix debt_ceiling.explain`. That is the one text in the output that the config's author wrote, and it is
escaped like the rest, line by line. Everything else in a line (file names, findings, notes, a tag's reason,
what git says) is on one line, and the output of `mix compile` and of the tasks' errors is escaped the same
way. In that text:

- a line break is printed as `\n`, and any other control character, the C1 controls (U+0080 to U+009F)
  included, as `\xNN`;
- a line or paragraph separator (U+2028, U+2029) and a bidi embedding, override or isolate (U+202A to
  U+202E, U+2066 to U+2069) as `\u{NNNN}`;
- a `::` that starts a line, after any white space (GitHub's runner trims a line before it looks for a command),
  as `\::`, and `##[` anywhere (its older command) as `#\#[`.

So nothing in a scanned file, a file name, a key, a tag or what git says can make a line of its own, or a
command that a CI reads, such as `::error` or `##[error]`. The package prints no such command lines
itself.

## Commands

### `mix debt_ceiling`

```
mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]
```

The local run counts every rule and prints the report. It rewrites a ceiling rule's baseline when the rows
differ from the counts and the total did not rise, against the committed baseline or, with `--base`, the
base side (so a fall is kept and rows follow moved code), and prints each file it wrote:
`Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.` It never raises a total, does not
seed a missing baseline above the base side's total, and writes nothing for a rule whose source or
base-side baseline could not be read.

- `--check` - CI mode: writes nothing. Also fails a rule whose committed total is above its count (a fall
  nobody committed), a rule whose committed rows differ from its counts at the same total (a rise in one
  file offset by a fall in another is allowed, but the file must say so), and a ceiling rule with no
  committed baseline, whatever the tier. A `tier: :reviewed` rule that rose over the committed file fails
  too (see below). Each note names the rows that changed (`lib/a.ex: 3 -> 2`), ten at most, then "and N
  more". The fix is `mix debt_ceiling` and a commit of the file.
- `--base REF` - also compare with the base side of `REF` (see [What the base comparison adds](#what-the-base-comparison-adds)).
- `--rule NAME` - run only this rule; repeat for more.
- `--today YYYY-MM-DD` - the date the run treats as today (default: today, UTC), for
  [deadlines](debt-tags.md#deadlines). The report goes by it; what the compiler prints does not.

Exit status: 1 when any rule fails (a hard violation, a hard rule whose source failed, a baseline in
conflict or unreadable, an overdue debt tag with `on_due: :fail`, or a `--check` failure), when the
project had to compile and did not, or on a usage error; otherwise 0, whatever the reviewed and advisory
rules found.

### `mix debt_ceiling.update`

```
mix debt_ceiling.update [--rule NAME]... [--base REF]
```

Rewrites the baselines to the current counts, rises included. Use it for a rule that is `:reviewed`, or
when the team agreed to a rise, with an `allow_rise:` (see [When the team agrees to a rise](#when-the-team-agrees-to-a-rise)). It
also replaces a baseline that holds merge conflict markers, which is how a conflict in a baseline file is
resolved. With `--base`, a rise it wrote is still reported against the base side (and fails a hard
rule). An overdue debt tag never fails an update.

### `mix debt_ceiling.report`

```
mix debt_ceiling.report [--format terminal|json] [--base REF] [--rule NAME]... [--today YYYY-MM-DD] [--out PATH]
```

Renders the report without writing any baseline. It judges as `--check` does, and exits 0 whatever it
finds (gate with `mix debt_ceiling --check`). With `--today` it shows what will be overdue on that date.
JSON is written only to `--out`, so compiler output on stdout cannot corrupt it.

### `mix debt_ceiling.explain`

```
mix debt_ceiling.explain RULE
```

Prints the rule's message, source, policy, tier, paths and excludes, and what it counts: the pattern or
regex, where it is allowed and what exempts a line.

## The JSON report

`mix debt_ceiling.report --format json --out report.json` writes a document with `"schema": 1`, every
finding with its fingerprint, and the overdue tags in `"overdue"`. These fields are for tools:

- Each rule has `"reasons"`, a list of why it did not pass: `rise`, `uncommitted_rise`, `uncommitted_fall`,
  `stale_baseline`, `no_baseline`,
  `overdue`, `error`, `violation`.
- In `groups[]`, `base_total` is a number or `null`, and `"base"` says which: `"known"`, `"missing"` (the
  base side has no baseline) or `"unknown"`.
- A debt tag finding has `data.reason`, `data.instead` and `data.until`. `data.deadline` is the object
  of the deadline once it is overdue, and `null` before. `data.overdue` is a boolean on both kinds of finding.
- A call that is in a template has `data.at`, the template's file and line.
- With `--base`, `lifecycle.changed_settings` lists the settings (`deadlines`, `debt_tags`, `strict`)
  that changed, and `lifecycle.raised_allowances` the rules whose `allow_rise:` is new or has a higher `to`.
- A rule has `"allow_rise"`: `null`, or `{"to", "reason", "applied", "left"}` when it sets `allow_rise:`, `applied`
  being true when it is why a rise against the base side did not fail (a `"review"`; never for a rule that
  fails), and `left` what the base side's total leaves under `to` (`null` without a base total).
- Each finding has `"count"`, what it adds to its key's row: 1 unless its source says otherwise, and 0 for
  a debt tag's own finding. A ceiling's `"total"` is the sum, not the number of findings.
- A signal finding has the boolean `violation`.

The format may change before 0.1.0.

## Git and platforms

`--base` and ledger rules run git. If `git` is not on the `PATH`, set the executable (a name or a path) in
`config/config.exs`:

```elixir
config :debt_ceiling, git_executable: "/opt/bin/git"
```

Git commands whose output is parsed as data (reading a base side's files, listing changed and untracked
files) run git through a POSIX `sh`, to discard its stderr; worktree paths are resolved with `sh` too.
Every other git call runs `git` directly. So Windows is not supported in 0.1.

The package writes under `.debt_ceiling/` (baselines), `_build/debt_ceiling/` (the ledger cache, pruned
of files older than 30 days, and temporary worktrees), `_build/<env>/debt_ceiling/` (the debt tag
compiler's records and caches) and, where you ask with `--out PATH`, that path. While a ledger base side
is computed, git itself registers the temporary worktree under `.git/worktrees/`; it is removed
afterwards. The package makes no network calls.
