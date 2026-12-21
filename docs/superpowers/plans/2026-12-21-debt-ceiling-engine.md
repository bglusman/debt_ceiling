# debt_ceiling Plan A: the engine — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for
> tracking.

**Goal:** A working `debt_ceiling` Mix project whose `mix debt_ceiling` ratchets pattern-counter and regex
rules against committed baselines, compares with a base branch, and reports in the terminal and as JSON.

**Architecture:** Pure policy modules (ceiling, ledger, signal) take findings and baselines and return
outcomes; a runner wires config, sources, git and baseline files around them; Mix tasks are thin. Sources
implement one behaviour. Everything reads paths relative to the project root.

**Tech Stack:** Elixir ~> 1.18 (built-in `JSON`), ExUnit, `stream_data` (test only), git CLI.

**Spec:** `docs/superpowers/specs/2026-12-18-debt-ceiling-design.md` (sections 3, 5, 6.1, 6.2, 6.3 items 1
and the regex source, 6.4, 6.6, 6.7, 6.9 terminal and JSON, 7).

**Later plans:** Plan B (debt tags: tracer, compiler, warnings, deadlines, config tags; spec 6.5) and Plan C
(cycles, shapes, hotspots, Credo adapter, markdown comment, CI workflow, Igniter installer; spec 6.3 items
3-6, 6.8, 6.9 markdown, 6.10). Each is written after the plan before it lands, against the real interfaces.

## Global Constraints

- `elixir: "~> 1.18"` in `mix.exs`; JSON through Elixir's `JSON` module; **no runtime or hard dependencies**.
  Allowed deps: `{:stream_data, "~> 1.1", only: :test}`, `{:ex_doc, "~> 0.34", only: :dev, runtime: false}`.
- Users install it as `{:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false}`.
- MIT licence; `LICENSE` and `README.md` (first line: `Looking for the Ruby gem? See the [master branch](https://github.com/bglusman/debt_ceiling/tree/master).`).
- Every path in a finding, baseline or report is relative to the project root, with `/` separators.
- The package writes only under `.debt_ceiling/` (baselines) and `_build/debt_ceiling/` (cache, worktrees).
- No network access at run time.
- Exit code non-zero only for a `:fail` outcome (spec 6.2, "Outcomes and exit codes").
- Baseline file: header lines `# rule: <name>` and `# version: 1` only; rows `key-columns<TAB>count`,
  sorted; total = sum of rows; a zero-debt rule keeps a header-only file (spec 6.7).
- Local-run message when a baseline changes, exactly: `Updated .debt_ceiling/<rule>.txt (<old> -> <new>). Commit this change.`
- Default tiers **(plan's call, consistent with spec 6.8 and 6.5)**: `:hard` for ceiling rules, `:advisory`
  for ledger and signal rules, unless the rule sets `tier:`.

## Review Focus

1. **No `.debt_ceiling.exs`:** `mix debt_ceiling` exits 1 with `No .debt_ceiling.exs found. Run mix igniter.install debt_ceiling, or create one (see the README).` — test in Task 14.
2. **A baseline file holding git conflict markers:** `mix debt_ceiling` and `--check` fail naming the file and `mix debt_ceiling.update`; `update` overwrites it — tests in Tasks 4 and 11.
3. **A source file that does not parse:** the pattern rule fails with the file and the parser's line, never counts it as zero — test in Task 9.
4. **Rows for files deleted since the baseline:** they drop out on the next local write; a deletion lowers the total — test in Task 11.
5. **`--base` on a shallow clone or an unknown ref:** fails with `Cannot find the merge base of <ref> and HEAD; fetch more history (fetch-depth: 0) or check the ref.` — test in Task 8.

---

### Task 1: Project scaffold and `Finding`

**Files:**
- Create: `mix.exs`, `.formatter.exs`, `.gitignore`, `LICENSE`, `README.md`, `lib/debt_ceiling.ex`,
  `lib/debt_ceiling/finding.ex`, `test/test_helper.exs`, `test/debt_ceiling/finding_test.exs`

**Interfaces:**
- Produces:
  - `%DebtCeiling.Finding{rule: atom, kind: atom, file: String.t, line: pos_integer | nil, key: [String.t], scope: {module, atom, arity} | {module, :body} | nil, message: String.t, fingerprint: String.t | nil, data: map}` (`key` defaults to `[file]` through `new/1`).
  - `DebtCeiling.Finding.new(keyword) :: t` — fills `key` and `fingerprint` when not given.
  - `DebtCeiling.Finding.normalize_message(String.t) :: String.t` — every run of digits becomes `N`.
  - `DebtCeiling.Finding.assign_fingerprints([t]) :: [t]` — fingerprint = lowercase hex SHA-256 of
    `rule|file|inspect(scope)|normalize_message(message)|occurrence_index`, where the occurrence index counts
    earlier findings with the same rule, file, scope and normalized message, in input order; findings that
    already have a fingerprint keep it.

- [ ] **Step 1:** `mix new debt_ceiling --module DebtCeiling` in the repo root (it already holds `docs/`); set
  `elixir: "~> 1.18"`, the two allowed deps, `package/0` (MIT, links to GitHub), `docs/0`. Add `LICENSE`
  (MIT, Brian Glusman, 2026) and the README first line from Global Constraints plus one paragraph from spec
  section 1.
- [ ] **Step 2: Write failing tests** in `finding_test.exs`:
  - `new/1 defaults key to [file]`: `Finding.new(rule: :r, kind: :call, file: "lib/a.ex", message: "m").key == ["lib/a.ex"]`.
  - `normalize_message/1 replaces numbers`: `"complexity 14 > 9"` → `"complexity N > N"`.
  - `fingerprints ignore line numbers`: two findings differing only in `line` get equal fingerprints.
  - `fingerprints separate repeats in one scope`: two identical findings get different fingerprints, and
    reordering unrelated findings before them does not change either.
  - `an explicit fingerprint is kept`.
- [ ] **Step 3:** Run `mix test test/debt_ceiling/finding_test.exs`; expect failures (module undefined).
- [ ] **Step 4:** Implement `DebtCeiling.Finding`.
- [ ] **Step 5:** `mix test` and `mix format --check-formatted` pass.
- [ ] **Step 6:** Commit `feat: scaffold project and Finding`.

### Task 2: `Rule` and `Config`

**Files:**
- Create: `lib/debt_ceiling/rule.ex`, `lib/debt_ceiling/config.ex`, `lib/debt_ceiling/packs.ex`,
  `lib/debt_ceiling/source.ex`, `test/debt_ceiling/config_test.exs`

**Interfaces:**
- Consumes: nothing.
- Produces:
  - `%DebtCeiling.Rule{name: atom, source: module, policy: :ceiling | :ledger | :signal, tier: :hard | :reviewed | :advisory, paths: [String.t] | nil, exclude: [String.t], opts: keyword, digest: String.t}` — `digest` is the SHA-256 hex of `:erlang.term_to_binary({source, policy, tier, paths, exclude, opts}, [:deterministic])`, used to notice a changed rule.
  - `%DebtCeiling.Config{root: String.t, paths: [String.t], exclude: [String.t], packs: [atom], warnings: :diagnostics | :compiler, rules: [Rule.t], debt_tags: list, raw: keyword}`.
  - `DebtCeiling.Config.load(root :: String.t) :: {:ok, t} | {:error, :not_found} | {:error, String.t}`.
  - `DebtCeiling.Config.from_keyword(keyword, root :: String.t) :: {:ok, t} | {:error, String.t}` (also used for a base branch's config text in Task 11).
  - `DebtCeiling.Packs.rules(atom) :: {:ok, keyword} | :error`, with no packs defined yet (Plan C adds `:structure`); an unknown pack is an error naming the known ones.
  - Behaviour `DebtCeiling.Source` exactly as spec 6.4, plus `@callback option_keys() :: [atom]` (optional;
    a source without it accepts no extra keys).
  - Source resolution: `source: :pattern` → `DebtCeiling.Sources.Pattern`, `source: :regex` → `DebtCeiling.Sources.Regex`, a module → itself; a rule with a `pattern:` key and no `source:` is `:pattern`.
- Rules: top-level keys allowed: `paths exclude packs warnings rules debt_tags deadlines`; rule keys
  allowed: `source policy tier paths exclude message` plus the keys the source declares through
  `option_keys/0`. Default top-level `paths`: `["lib"]`, or every
  `apps/*/lib` that exists when `root/apps` exists. `policy` defaults to the source's `default_policy/0`;
  `tier` per Global Constraints.

- [ ] **Step 1: Write failing tests:**
  - `load/1 returns :not_found without a file`.
  - `defaults paths to lib`; `defaults paths to apps/*/lib in an umbrella` (tmp dir with `apps/a/lib`, `apps/b/lib`) → `["apps/a/lib", "apps/b/lib"]`.
  - `an unknown top-level key is an error naming the known keys`: a config with the typo key `unknwon: 1` gives `{:error, msg}` with `msg =~ "unknwon"` and `msg =~ "paths"`.
  - `an unknown rule key is an error naming the rule and the known keys`.
  - `an unknown pack is an error`.
  - `a rule's tier defaults by policy`: pattern rule → `:hard`.
  - `digest changes when an option changes and not when key order changes`.
  - `a config file that raises is an error with the message`.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement. `load/1` evaluates `.debt_ceiling.exs` with `Code.eval_file/1`; the result must
  be a keyword list.
- [ ] **Step 4:** Tests pass.
- [ ] **Step 5:** Commit `feat: load and validate .debt_ceiling.exs`.

### Task 3: File selection

**Files:**
- Create: `lib/debt_ceiling/files.ex`, `test/debt_ceiling/files_test.exs`

**Interfaces:**
- Consumes: `Config`, `Rule` (Task 2).
- Produces: `DebtCeiling.Files.for_rule(Config.t, Rule.t, glob :: String.t) :: [String.t]` — sorted
  relative paths under the rule's `paths` (or the config's when the rule has none) matching `glob`
  (default `"**/*.{ex,exs}"`), minus the union of config and rule `exclude` (a directory prefix or a glob).

- [ ] **Step 1: Write failing tests:** rule paths replace config paths; excludes union; an exclude that is a
  directory prefix removes everything under it; paths with spaces work; results are relative and sorted;
  a configured path that does not exist yields `[]` (no crash).
- [ ] **Step 2-4:** Run, implement with `Path.wildcard/2` relative to root, pass.
- [ ] **Step 5:** Commit `feat: select files per rule`.

### Task 4: Baseline files

**Files:**
- Create: `lib/debt_ceiling/baseline.ex`, `test/debt_ceiling/baseline_test.exs`

**Interfaces:**
- Produces:
  - `%DebtCeiling.Baseline{rule: atom, rows: %{[String.t] => pos_integer}}`.
  - `Baseline.total(t) :: non_neg_integer`.
  - `Baseline.path(root, rule) :: String.t` → `<root>/.debt_ceiling/<rule>.txt`.
  - `Baseline.parse(String.t, rule) :: {:ok, t} | {:error, :conflict} | {:error, String.t}` — `:conflict`
    when any line starts with `<<<<<<<`, `=======` or `>>>>>>>`.
  - `Baseline.read(root, rule) :: {:ok, t} | :missing | {:error, :conflict | String.t}`.
  - `Baseline.format(t) :: String.t` — `# rule: <rule>\n# version: 1\n` then rows sorted by key, each
    `Enum.join(key ++ [count], "\t")`; rows with count 0 are omitted.
  - `Baseline.write(root, t) :: :ok` (creates `.debt_ceiling/`).
  - `Baseline.from_findings(rule, [Finding.t]) :: t` — counts findings by `key`.

- [ ] **Step 1: Write failing tests:** format/parse round trip (property test with StreamData over keys of
  1-4 columns without tabs or newlines); total is the row sum; zero-debt rule formats to header only and
  parses back to empty rows; conflict markers give `{:error, :conflict}`; a malformed count line is an error
  naming the line number; formatting is independent of insertion order.
- [ ] **Step 2-4:** Run, implement, pass.
- [ ] **Step 5:** Commit `feat: baseline file format`.

### Task 5: `Context`, `Outcome`, ceiling policy

**Files:**
- Create: `lib/debt_ceiling/context.ex`, `lib/debt_ceiling/outcome.ex`,
  `lib/debt_ceiling/policy/ceiling.ex`, `test/debt_ceiling/policy/ceiling_test.exs`

**Interfaces:**
- Produces:
  - `%DebtCeiling.Context{root: String.t, config: Config.t, rule: Rule.t, files: [String.t], changed_files: [String.t] | nil, cache_dir: String.t, today: Date.t}`.
  - `%DebtCeiling.Outcome{rule: atom, policy: atom, tier: atom, status: :pass | :review | :fail, total: non_neg_integer | nil, baseline_total: non_neg_integer | nil, base_total: non_neg_integer | nil, rose: [{[String.t], non_neg_integer, non_neg_integer}], findings: [Finding.t], new: [Finding.t], resolved: [Finding.t], notes: [String.t], error: String.t | nil}`.
  - `DebtCeiling.Policy.Ceiling.evaluate(Rule.t, findings :: [Finding.t], committed :: Baseline.t | :missing, base_total :: non_neg_integer | :missing | nil) :: Outcome.t`
    - counted total > committed total → violation; `rose` lists keys whose count exceeds their row.
    - with `base_total` an integer: counted total > `base_total` is also a violation, note `"rose from <base> to <counted> against the base branch"`.
    - `base_total: :missing` → note `"new rule: <counted>"`, no violation from the base.
    - committed `:missing` (no file in the working tree) → no violation from the committed side; note `"no baseline yet"`.
    - violation status by tier: hard → `:fail`, reviewed → `:review`, advisory → `:pass` with the note kept.

- [ ] **Step 1: Write failing tests** (pure, no files): equal totals pass; a rise fails for hard, reviews for
  reviewed, passes with a note for advisory; a move between keys with an equal total passes; `rose` names
  only the keys that grew; a fall passes; base rise fails even when the committed file was raised to match;
  `:missing` base gives the "new rule" note.
- [ ] **Step 2-4:** Run, implement, pass.
- [ ] **Step 5:** Commit `feat: ceiling policy`.

### Task 6: Ledger and signal policies

**Files:**
- Create: `lib/debt_ceiling/policy/ledger.ex`, `lib/debt_ceiling/policy/signal.ex`,
  `test/debt_ceiling/policy/ledger_test.exs`, `test/debt_ceiling/policy/signal_test.exs`

**Interfaces:**
- Consumes: `Rule`, `Finding`, `Outcome` (Tasks 2, 1, 5).
- Produces:
  - `Policy.Ledger.evaluate(Rule.t, head :: [Finding.t], base :: [Finding.t] | nil, changed_files :: [String.t] | nil) :: Outcome.t` — by fingerprint: `new` (in head only), `resolved` (in base only), changed (same fingerprint, different `data`; counted as new when `rule.opts[:count_changed]`), existing. With `rule.opts[:scope] == :changed` and `changed_files` given, only findings whose `file` or `data[:files]` intersect `changed_files` are considered. A non-empty `new` is a violation (status by tier). `base == nil` (no `--base`) → all findings reported, no violation, note `"no base to compare with"`.
  - `Policy.Signal.evaluate(Rule.t, [Finding.t]) :: Outcome.t` — a finding is a violation when `finding.data[:violation] == true` (the source decides the threshold); status by tier.

- [ ] **Step 1: Write failing tests:** new/resolved/existing split; changed data is not new unless
  `count_changed: true`; scope `:changed` filters by `file` and by `data[:files]`; nil base gives no
  violation; signal violation by tier.
- [ ] **Step 2-4:** Run, implement, pass.
- [ ] **Step 5:** Commit `feat: ledger and signal policies`.

### Task 7: Test git repositories

**Files:**
- Create: `test/support/git_repo.ex` (add `elixirc_paths(:test)` with `test/support`),
  `test/support/git_repo_test.exs`

**Interfaces:**
- Produces (test only): `DebtCeiling.Test.GitRepo.new() :: path` (tmp dir, `git init -b main`, user name and
  email set, `commit.gpgsign false`); `write(path, rel, content)`; `commit(path, message) :: sha`;
  `branch(path, name)`; `checkout(path, ref)`; `merge_no_ff(path, ref) :: sha` (builds a merge commit like
  GitHub's merge ref: first parent = current branch). Every `System.cmd` call clears `GIT_DIR`,
  `GIT_WORK_TREE`, `GIT_INDEX_FILE`.

- [ ] **Step 1:** Test: a repo with two commits on `main`, a branch with one more, and a merge commit whose
  first parent is `main`'s tip.
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `test: throwaway git repositories`.

### Task 8: Git and the base side

**Files:**
- Create: `lib/debt_ceiling/git.ex`, `lib/debt_ceiling/base_side.ex`, `test/debt_ceiling/base_side_test.exs`

**Interfaces:**
- Consumes: `GitRepo` (Task 7, tests only).
- Produces:
  - `Git.rev_parse(root, ref) :: {:ok, sha} | {:error, String.t}`; `Git.parents(root, sha) :: [sha]`;
    `Git.merge_base(root, a, b) :: {:ok, sha} | {:error, String.t}`; `Git.show(root, sha, rel_path) :: {:ok, String.t} | :missing`;
    `Git.changed_files(root, from_sha, to_ref) :: [String.t]` (`git diff --name-only -M`);
    `Git.ancestor?(root, a, b) :: boolean`; `Git.tree(root, sha) :: sha`.
  - `BaseSide.resolve(root, ref) :: {:ok, %{commit: sha, mode: :merge_ref | :merge_base, behind?: boolean}} | {:error, String.t}`
    - HEAD has two parents and the first equals `rev_parse(ref)` → `mode: :merge_ref`, `commit: ref's sha`.
    - otherwise → `merge_base(ref, HEAD)`, `mode: :merge_base`, `behind?: not ancestor?(ref, HEAD)`.
    - no merge base, or ref unknown → `{:error, "Cannot find the merge base of <ref> and HEAD; fetch more history (fetch-depth: 0) or check the ref."}`.
- All git calls: `System.cmd("git", ["-C", root | args], stderr_to_stdout: true, env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}])`.

- [ ] **Step 1: Write failing tests:** merge-ref mode picks the base tip; branch mode picks the merge base and
  reports `behind?: true` after `main` moves; an unknown ref and an unrelated history give the exact error;
  `show/3` returns `:missing` for an absent path; `changed_files` follows a rename.
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: resolve the base side`.

### Task 9: Pattern counter source

**Files:**
- Create: `lib/debt_ceiling/ast/scope.ex`, `lib/debt_ceiling/sources/pattern.ex`,
  `test/debt_ceiling/sources/pattern_test.exs`, fixtures under `test/fixtures/pattern/`

**Interfaces:**
- Consumes: `Source`, `Context`, `Finding` (Tasks 5, 1), `Files.for_rule/3` (Task 3).
- Produces:
  - `DebtCeiling.AST.Scope.walk(quoted, acc, fun)` — prewalks a file's AST tracking the current module
    (nested `defmodule` names joined, `__MODULE__` resolved), `alias` (including `alias A.{B, C}` and `as:`),
    `import` (with `only:`), and the enclosing `{module, fun, arity}` or `{module, :body}`; calls
    `fun.(node, %{module, aliases, imports, scope}, acc)`. Plan C reuses it for cycles.
  - `DebtCeiling.Sources.Pattern` implements `Source`: `id: :pattern`, `default_policy: :ceiling`,
    `option_keys: [:pattern, :allowed_in, :exempt_marker]`.
  - Pattern forms (spec 6.3 item 1):
    `{:call, Module, :fun | [:fun] | :any}`, `{:call, Module, :fun, arity}`, `{:module, Module}`,
    `{:struct, Module}`, `{:attribute, :name}`, `{:match, quoted_pattern}` (matched with a `match?/2`
    built at config load via `Code.eval_quoted`). Calls match after alias expansion and through
    imports (an imported `get_env/2` from `import Application` counts).
  - `allowed_in`: files (exact relative paths or globs) where the pattern is not counted.
  - `exempt_marker`: a comment string; an occurrence on a line whose own trailing comment, or the previous
    line's comment, contains it is not counted (`Code.string_to_quoted_with_comments/2`).
  - A file that fails to parse → `{:error, "lib/x.ex:3: <parser message>"}` for the whole rule.

- [ ] **Step 1: Write failing tests** (fixtures as files):
  - counts `Application.get_env/2` called directly, through `alias Application, as: App`, and through `import Application`;
  - does not count the same call in an `allowed_in` file;
  - does not count an occurrence with `# seam:` on its line or the line above;
  - arity form counts only that arity;
  - `{:struct, M}` counts `%M{}` construction and match, not `M.new()`;
  - `{:attribute, :doc}` counts `@doc` uses;
  - `{:match, quote(do: Process.put(_, _))}` counts matches;
  - scope is `{Mod, :fun, 2}` inside a function and `{Mod, :body}` in a module body;
  - nested modules resolve `__MODULE__`;
  - a syntax error returns `{:error, msg}` with the file and line (Review Focus 3).
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: AST pattern counters`.

### Task 10: Regex source

**Files:**
- Create: `lib/debt_ceiling/sources/regex.ex`, `test/debt_ceiling/sources/regex_test.exs`

**Interfaces:**
- Produces: `DebtCeiling.Sources.Regex` (`id: :regex`, `default_policy: :ceiling`,
  `option_keys: [:regex, :glob, :allowed_in, :exempt_marker]`); `regex:` is a `Regex` or a string compiled
  with `[:unicode]`; `glob:` defaults to `"**/*"` under the rule's paths; one finding per match with its
  line; `exempt_marker` here means the marker text appears on the same or previous line.

- [ ] **Step 1: Write failing tests:** counts per file and line; respects glob and `allowed_in`; skips
  binary files (a NUL byte in the first 8 KB); exempt marker on the previous line; an invalid regex string is
  a config error at load.
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: regex counters`.

### Task 11: Runner — local, check, update, base

**Files:**
- Create: `lib/debt_ceiling/runner.ex`, `lib/debt_ceiling/report.ex`, `test/debt_ceiling/runner_test.exs`,
  `test/debt_ceiling/runner_property_test.exs`

**Interfaces:**
- Consumes: everything above.
- Produces:
  - `%DebtCeiling.Report{root: String.t, mode: :local | :check | :update, base: map | nil, outcomes: [Outcome.t], lifecycle: %{new_rules: [atom], removed_rules: [atom], changed_rules: [atom]}, written: [{atom, old_total, new_total}], today: Date.t}`.
  - `Report.exit_status(t) :: 0 | 1` — 1 when any outcome is `:fail`, or (mode `:check`) any ceiling's committed total is above its counted total, or any baseline was in conflict.
  - `Runner.run(root, opts) :: {:ok, Report.t} | {:error, String.t}` with
    `opts: [mode: :local | :check | :update, base: String.t | nil, rules: [atom] | nil, today: Date.t]`.
- Behaviour (spec 6.1, 6.2):
  - **local:** for each ceiling rule, write the baseline when its rows differ from the counts **and** the
    counted total is not above the committed total (missing file counts as "write"); record in `written`.
    Never write a higher total.
  - **check:** write nothing; a committed total above the counted total adds note `"uncommitted fall: run mix debt_ceiling and commit .debt_ceiling/<rule>.txt"` and makes exit status 1; stale rows with an equal total do not.
  - **update:** write every ceiling rule's counts (rises included), overwriting a conflicted file.
  - **conflict:** in local and check modes a conflicted baseline makes that rule `:fail` with error `".debt_ceiling/<rule>.txt has merge conflict markers; run mix debt_ceiling.update"`.
  - **base:** `BaseSide.resolve/2`; base totals from `Git.show(root, base, ".debt_ceiling/<rule>.txt")`
    (`:missing` → new rule); base config from `Git.show(root, base, ".debt_ceiling.exs")` evaluated with
    `Config.from_keyword/2` (missing or failing → every rule new, note in lifecycle); `removed_rules` =
    in base config, not in HEAD's; `changed_rules` = same name, different `digest`. `behind?` adds note
    `"your branch is behind <ref>; totals compare with the merge base"`.
  - **ledger rules with base:** see Task 12; without base, `Ledger.evaluate(rule, head, nil, nil)`.
  - A source returning `{:error, msg}` → outcome `:fail` for hard, else `:review`/`:pass` by tier, with
    `error: msg`; never treated as zero findings.

- [ ] **Step 1: Write failing tests** (temp git repos; a stub source in `test/support/stub_source.ex` reads
  its findings from `stub_findings.exs` in the checkout it is given, so each commit, and the base worktree in
  Task 12, carries its own findings):
  - local run seeds a missing baseline and records `written`;
  - local run lowers a fallen total and prints nothing itself (the task prints; Task 14);
  - local run refuses to write a rise and the outcome fails;
  - check mode writes nothing and exits 1 on an uncommitted fall, 0 on stale rows with an equal total;
  - update writes a rise; then `--base` reports the rise as `:fail` for a hard rule;
  - a conflicted baseline fails local and check, and update replaces it (Review Focus 2);
  - rows for a deleted file vanish on the next local write and the total falls (Review Focus 4);
  - base: a rule missing on the base is listed in `new_rules` and does not fail; a removed and a changed
    rule are listed;
  - base after `main` lowered its ceiling, on a merge ref: no false rise (spec 6.2 "The base side");
  - a failing source is `:fail` for hard with the error text.
- [ ] **Step 2: Property test** (StreamData): for random sequences of count changes and runs in
  local/check/update modes — a local run never writes a total above the committed one; after `update`,
  `check` exits 0; after a simulated conflict (markers written into a baseline), `update` then `check` equals
  a clean `update` then `check`.
- [ ] **Step 3-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: runner with local, check, update and base modes`.

### Task 12: Ledger base side via a worktree

**Files:**
- Create: `lib/debt_ceiling/worktree.ex`, `test/debt_ceiling/worktree_test.exs`; modify
  `lib/debt_ceiling/runner.ex`

**Interfaces:**
- Consumes: `Git` (Task 8), `Runner` (Task 11).
- Produces: `Worktree.with_checkout(root, sha, fun :: (path -> result)) :: result` — runs
  `git worktree prune`, then `git worktree add --detach <root>/_build/debt_ceiling/worktrees/<sha> <sha>`,
  calls `fun`, and removes the worktree in an `after` block (`git worktree remove --force`).
  `Runner` runs each ledger rule's source on that path with **HEAD's** config and rule (`Context.root` =
  the worktree path), caching findings as ETF at
  `_build/debt_ceiling/cache/<tree>-<source version>-<rule digest>.etf`; a cache hit skips the checkout.
- Ledger sources with `needs: :compiled` are refused with `"<rule>: compiled ledger sources are not supported in 0.1.0"`.

- [ ] **Step 1: Write failing tests:** a stub ledger source on a two-commit repo reports one new and one
  resolved finding against the base; the worktree directory is gone afterwards, also when the source raises;
  a second run hits the cache (the stub records calls); a crashed earlier run's stale worktree entry is pruned.
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: ledger base side through a temporary worktree`.

### Task 13: Terminal and JSON reports

**Files:**
- Create: `lib/debt_ceiling/format/terminal.ex`, `lib/debt_ceiling/format/json.ex`,
  `test/debt_ceiling/format/terminal_test.exs`, `test/debt_ceiling/format/json_test.exs`

**Interfaces:**
- Consumes: `Report`, `Outcome` (Tasks 11, 5).
- Produces:
  - `Format.Terminal.render(Report.t) :: IO.chardata` — order: lifecycle changes, then outcomes by status
    (`:fail`, `:review`, `:pass`) then rule name; each failing ceiling shows `rule: <counted> (baseline
    <committed>[, base <base>])`, the keys that rose with old -> new counts, and the rule's `message`;
    ledger shows new then resolved; errors shown verbatim; ANSI colour only when `IO.ANSI.enabled?/0`.
  - `Format.JSON.render(Report.t) :: String.t` — `JSON.encode!/1` of
    `%{"schema" => 1, "mode", "base" => %{"commit","mode","behind"} | nil, "lifecycle", "written", "rules" => [%{"name","policy","tier","status","total","baseline_total","base_total","rose","error","notes","findings" => [%{"rule","kind","file","line","key","scope","message","fingerprint","data","state"}]}]}`
    where `state` is `"new" | "resolved" | "existing"` for ledgers and `nil` otherwise; `scope` rendered as
    `"Mod.fun/2"` or `"Mod (body)"`.

- [ ] **Step 1: Write failing tests:** terminal order and content for a report with one fail, one review,
  one pass and a new rule; no ANSI when disabled; JSON round-trips through `JSON.decode!/1` with
  `"schema" == 1` and the fields above; findings with tuple scopes render as strings.
- [ ] **Step 2-4:** Implement, pass.
- [ ] **Step 5:** Commit `feat: terminal and JSON reports`.

### Task 14: Mix tasks and an end-to-end test

**Files:**
- Create: `lib/mix/tasks/debt_ceiling.ex`, `lib/mix/tasks/debt_ceiling.update.ex`,
  `lib/mix/tasks/debt_ceiling.report.ex`, `lib/mix/tasks/debt_ceiling.explain.ex`,
  `test/mix/tasks/debt_ceiling_test.exs`, `test/e2e_test.exs`

**Interfaces:**
- Consumes: `Runner.run/2`, `Report.exit_status/1`, `Format.*` (Tasks 11, 13), `Config.load/1`.
- Produces:
  - `mix debt_ceiling [--check] [--base REF] [--rule NAME]... [--today YYYY-MM-DD]`: prints the terminal
    report and each written baseline as the exact line in Global Constraints; exits with
    `exit_status/1` (`exit({:shutdown, 1})` on 1).
  - `mix debt_ceiling.update [--rule NAME]...`.
  - `mix debt_ceiling.report --format terminal|json [--base REF] [--out PATH]`: `json` without `--out` is an
    error `"--format json needs --out PATH"`; writes nothing under `.debt_ceiling/`.
  - `mix debt_ceiling.explain RULE`: prints the rule's `message`, its source, policy, tier, paths, and the
    source's `explain/1` text when defined.
  - No config → exits 1 with the exact message in Review Focus 1.
  - Unknown switches → error listing the valid ones (`OptionParser.parse!/2` with `strict:`).

- [ ] **Step 1: Write failing tests:** each switch above, the no-config message, the json-needs-out error,
  the explain output for a pattern rule.
- [ ] **Step 2: Write the end-to-end test** (`test/e2e_test.exs`, tag `:e2e`): a throwaway repo with a small
  Elixir project, a `.debt_ceiling.exs` holding one pattern rule (`Application.get_env`) and one regex rule;
  run the tasks in-process with `Mix.Task.rerun/2` and `cd` into the repo:
  1. `mix debt_ceiling` seeds both baselines (exit 0, two "Updated" lines);
  2. add a call, commit on a branch → `mix debt_ceiling --check --base main` exits 1 naming the file;
  3. remove two calls → `mix debt_ceiling` lowers the baseline; `--check` exits 0 after commit;
  4. merge-ref scenario from Task 11 passes with no false rise.
- [ ] **Step 3-4:** Implement, pass. Run the whole suite: `mix test` and `mix format --check-formatted`
  pass with no compiler warnings (`mix compile --warnings-as-errors`).
- [ ] **Step 5:** Commit `feat: mix tasks`.

---

## After Plan A

Dogfood: add a `.debt_ceiling.exs` to this repository with one regex rule (no `IO.inspect` in `lib/`) and
run `mix debt_ceiling` in CI. Then write Plan B against the real `Runner`, `Outcome` and `Report`.
