# debt_ceiling Plan B: debt tags — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for
> tracking.

**Goal:** `@doc debt: [...]` / `@moduledoc debt: [...]` tags (and config tags for code the project cannot
edit) whose call sites are counted at compile time, ratcheted per tagged callee, warned about when newly
incurred, and given deadlines that yell (or fail, when asked).

**Architecture:** A compiler tracer records calls per source file into `_build/<env>/debt_ceiling/calls/`.
A custom Mix compiler (`compile.debt_ceiling`, after the Elixir compiler) reads tags from compiled docs
chunks plus config tags, joins them with the records, and prints warnings for call sites not in the
committed baseline. A source, `Sources.DebtTags`, turns the same join into findings for the engine; the
ceiling policy gains per-group gating so each tagged callee has its own ceiling. Deadlines become an
"Overdue debt" block in every report.

**Tech Stack:** Elixir ~> 1.18, Mix compiler and tracer APIs, ExUnit, throwaway Mix fixture projects.

**Spec:** `docs/superpowers/specs/2026-12-18-debt-ceiling-design.md`, section 6.5 (all of it), plus 6.1
("Who compiles", `preferred_envs`), 6.2, 6.4, 6.7 and 10 (spikes 1-3).

**Builds on:** Plan A (`plan-a-engine`, PR #47). Read the code; this plan names the modules to extend.

## Global Constraints

- Everything in Plan A's Global Constraints still binds (Elixir ~> 1.18, no runtime dependencies, paths
  relative to the root with `/`, writes only under `.debt_ceiling/`, `_build/debt_ceiling/`, `_build/<env>/debt_ceiling/` and `--out`, no network, bad input → `{:error, msg}` never a raise, exit non-zero only for `:fail`).
- The package is installed `only: [:dev, :test], runtime: false`; the tracer and compiler must be harmless
  when the dependency is absent (users guard them by environment; see Task 7) and must never break a
  production build.
- `@doc debt:` keys: `reason` (required, string), `instead` (string), `until` (`Date`), `strict`
  (boolean), `on_due` (`:warn` default or `:fail`). Unknown keys and a missing `reason` are reported, never
  silently accepted.
- Mix never fails a build on a custom compiler's warning diagnostics or `IO.warn/2` (verified): the compiler
  prints its own messages and returns `{:error, diagnostics}` only to fail a build.
- The new-call warning text, exactly (two lines):
  `debt: <Caller.fun/arity> now calls <Callee.fun/arity> (<reason>[, due <until>]).`
  `  Use <instead>. This raises its ceiling <old> -> <new>; CI refuses the rise.` (the `Use …` sentence
  only when `instead` is set; `CI refuses the rise.` only when the rule's tier is hard).
- A local run never writes a raised total, and writes nothing for a rule with a violation or an error
  (Plan A's rule) — per group here.

## Review Focus

1. **A project compiled without docs** (`elixirc_options: [docs: false]`, common in test): the compiler and
   the source fail loudly (`docs are disabled for <app>; debt tags cannot be read`), never count zero —
   test in Task 4.
2. **The tracer configured but the package missing in an environment** (`MIX_ENV=prod` with an unguarded
   config): the README's guarded snippet compiles in prod — test in Task 7 (a fixture compiled with
   `MIX_ENV=prod`).
3. **A stale `_build` restored from a CI cache** (records with old content hashes, or none): the source
   recompiles with `mix compile --force` once and then fails with a clear message if records are still
   missing — test in Task 5.
4. **A tagged function with default arguments** (`def f(a, b \\ 1)`): calls of every accepted arity count
   — test in Task 2.
5. **A tag whose callee has zero call sites on the base branch** gaining calls in a PR: refused like any
   rise (the tag's own definition row keeps the group present) — test in Task 1/5.

---

### Task 1: Per-group ceilings

**Files:** Modify `lib/debt_ceiling/policy/ceiling.ex`, `lib/debt_ceiling/runner/ceiling.ex`,
`lib/debt_ceiling/runner/base.ex` (base rows, not only totals), `lib/debt_ceiling/config.ex` (policy key),
`lib/debt_ceiling/outcome.ex`, formats; tests beside each.

**Interfaces:**
- New ceiling policy option `group_by: non_neg_integer()` (a key column index; default none = today's
  whole-rule total). Accepted only for `policy: :ceiling` (add to `@policy_keys`).
- With `group_by: i`, each distinct value of key column `i` is a group with its own total:
  - committed side: a group's counted total above its committed total is a violation (`rose` lists the
    rows); a group present in the counts but absent from the committed baseline is, in a local run, a
    seed (written), and under `--check` a failure with note `no committed baseline for <group>: run mix debt_ceiling and commit .debt_ceiling/<rule>.txt`;
  - base side: compare per group with the base baseline's rows; a group absent from the base baseline is
    new (note `new <group>: <total>`, no violation); a group absent from HEAD (fell to zero) is a fall.
  - `Outcome` gains `groups: [%{group: String.t(), total: n, baseline_total: n | nil, base_total: n | nil | :missing, status: :pass | :rose | :new}]` (empty for ungrouped rules); JSON emits it; terminal lists only groups that rose or are new.
- Uncommitted fall (check mode) is per group too.

- [ ] Step 1: failing tests (pure policy + runner with the stub source): per-group rise fails while the
  rule total is unchanged (a call moved from tag A to tag B); a move within a group passes; a new group
  seeds locally, fails `--check` until committed, and is "new" against a base without it; a group deleted
  from the committed file fails `--check`; base comparison per group, including Review Focus 5's shape.
- [ ] Steps 2-4: implement, pass, full suite.
- [ ] Step 5: commit `feat: per-group ceilings`.

### Task 2: Debt tags: metadata, beams and config

**Files:** Create `lib/debt_ceiling/tags.ex`, `test/debt_ceiling/tags_test.exs`, a fixture Mix project
under `test/fixtures/tagged_app/` compiled by the test into a temp build dir; modify `config.ex`
(validate `debt_tags:` and `deadlines:`).

**Interfaces:**
- `%DebtCeiling.Tags.Tag{target: {module, atom, arity} | module, reason, instead, until, strict, on_due, source: :doc | :moduledoc | :config, file: String.t | nil, line: pos_integer | nil, problems: [String.t]}`.
- `Tags.parse(meta :: keyword | term) :: {keyword, problems}` — validates keys and types per Global
  Constraints; problems are sentences naming the key (`unknown key :untill`, `reason is required`,
  `until must be a Date`).
- `Tags.from_docs(module) :: {:ok, [Tag.t]} | {:error, :no_docs | String.t}` — reads `Code.fetch_docs/1`;
  a function doc with `defaults: n` expands to one tag per accepted arity (Review Focus 4); `@doc false`
  plus `@doc debt:` still yields the tag (verified behaviour).
- `Tags.from_config(config) :: {:ok, [Tag.t]} | {:error, String.t}` — `debt_tags: [{Module, opts} | {{M, f, a}, opts}]`; validated at config load (Config errors for bad entries).
- `Tags.index(modules, cache_path) :: %{target => Tag.t}` — cached by `.beam` path + size + mtime in an
  ETF file (atomic write); only changed beams are re-read.
- Config gains `deadlines: [on_due: :warn | :fail]` validation (default `:warn`).

- [ ] Tests: each key's validation; defaults expansion; `@doc false` order cases; `@moduledoc debt:`; config
  tags; cache reuse (a second index call reads no beam whose mtime is unchanged); `:no_docs` for a module
  compiled with `docs: false`.
- [ ] Implement, pass, commit `feat: read debt tags from docs and config`.

### Task 3: The tracer and call records

**Files:** Create `lib/debt_ceiling/tracer.ex`, `lib/debt_ceiling/calls.ex` (record read/write/freshness),
tests compiling the fixture project with the tracer.

**Interfaces:**
- `DebtCeiling.Tracer.trace/2` handles `:start`, `:stop`, `{:remote_function, meta, m, f, a}`,
  `{:imported_function, meta, m, f, a}`, `{:remote_macro, ...}`, `{:imported_macro, ...}`,
  `{:struct_expansion, meta, m, keys}`; ignores `behaviour_info/1`, caller `{:__info__, 1}`, and struct
  expansions with `env.function == nil` (typespecs); dedups an imported+remote pair at one site; line from
  `meta[:line]`; caller `{env.module, env.function}` or `{env.module, :body}`; marks `via_macro` when
  `meta[:generated]` or `meta[:keep]`. Records accumulate in the process dictionary keyed by `env.file`
  and are written on `:stop` (spike: verify a file suspended by the parallel compiler keeps its records;
  if not, fall back to a per-file ETS table owned by a process started in the compiler's `run/1` — decide
  by test, record the decision in the report).
- `DebtCeiling.Calls` — record file per source file: `_build/<env>/debt_ceiling/calls/<sha256 of rel path>.etf`
  holding `%{file: rel, sha256: content hash, version: package version, calls: [%{caller, callee, line, kind, via_macro}]}`, written atomically; `Calls.read_all(build_dir)`; `Calls.stale(root, files, build_dir) :: [rel]` (no record, wrong hash or version); `Calls.prune(root, build_dir)` (records of deleted files). Paths relative to the umbrella root when in an umbrella (`Mix.Project.config()[:lockfile]` locates it).

- [ ] Tests: each event kind in the fixture (remote, imported, capture, struct, macro, `use`, module body,
  `@spec %S{}` ignored, `@behaviour` ignored, default-argument call, `quote location: :keep`); records
  survive and match content hashes; stale detection; prune.
- [ ] Implement, pass, commit `feat: tracer and call records`.

### Task 4: The compiler

**Files:** Create `lib/mix/tasks/compile.debt_ceiling.ex`, `lib/debt_ceiling/join.ex`; tests with the
fixture (single app and a two-app umbrella fixture).

**Interfaces:**
- `DebtCeiling.Join.call_sites(records, tags, opts) :: [%{caller, callee_tag, file, line, via_macro}]` —
  a module tag matches every call into the module (and struct uses); calls from inside the tagged module
  itself are excluded; `count_macro_generated: false` (config, default true) drops `via_macro`.
- `Mix.Tasks.Compile.DebtCeiling` (`use Mix.Task.Compiler`, `@recursive true`): no-op without
  `.debt_ceiling.exs` at the (umbrella) root; reads tags (Task 2) for project modules and for dependency
  modules that appear as callees; joins; loads the committed `.debt_ceiling/debt_calls.txt` (or the rule
  name configured for the `:debt_tags` source); prints the Global-Constraints warning for each call site
  whose key is not in the baseline, and one summary line `debt: <n> known call sites of tagged code in files just compiled`;
  prints overdue lines (Task 6) for every call site of an overdue tag in files just compiled; returns
  diagnostics (`:warning`) for editors.
  `warnings: :compiler` (config) or a tag's `strict: true`: new call sites return `{:error, diagnostics}`
  when `--warnings-as-errors` is in the args or `elixirc_options[:warnings_as_errors]` is true; the README
  notes `mix test --warnings-as-errors` does not pass the flag (verified).
  Docs disabled → `{:error, ...}` with Review Focus 1's message. Implements `manifests/0`, `clean/0`,
  `diagnostics/0`; ignores unknown args. Warns for `@doc debt:` above a `defp` in compiled files (AST scan
  of those files only).

- [ ] Tests: warning text exact; summary line; no warning for baselined sites; strict + `--warnings-as-errors`
  fails the compile, plain warning does not; umbrella: a tag in app B, a call in app A, a tag added to B
  later without touching A is found; `docs: false` error; defp warning; no `.debt_ceiling.exs` = no-op.
- [ ] Implement, pass, commit `feat: compile.debt_ceiling`.

### Task 5: The debt-tags source and compiling from the Mix tasks

**Files:** Create `lib/debt_ceiling/sources/debt_tags.ex`; modify `lib/debt_ceiling/cli.ex`,
`lib/debt_ceiling/config.ex` (`source: :debt_tags`), README.

**Interfaces:**
- `Sources.DebtTags` (`id: :debt_tags`, `default_policy: :ceiling`, `needs: :compiled`): validate_opts
  forces `group_by: 2` (the callee column) and refuses `policy:` other than ceiling; `findings/2` returns
  one finding per call site, key `[file, "Caller.fun/arity", "Callee.fun/arity"]` (module tags use the
  module name as the callee column), plus one finding per tag definition, key
  `[def_file_or_".debt_ceiling.exs", "(tag)", callee]`, so a tagged callee with no calls still has a
  group (Review Focus 5). Messages name the reason and `instead`.
- Freshness: before reading records, `Calls.stale/3` for the rule's files; if any, run
  `Mix.Task.rerun("compile", ["--force"])` once, then fail the rule with
  `call records are missing for <n> files; is DebtCeiling.Tracer in elixirc_options[:tracers] for this environment?` if still stale (Review Focus 3).
- CLI: the tasks compile when a configured rule's source is `:debt_tags` (as for custom sources).
  README: how to add `compilers:`, `tracers:` guarded by env (Task 7's snippet), and
  `def cli, do: [preferred_envs: [debt_ceiling: :test, "debt_ceiling.update": :test, "debt_ceiling.report": :test, "debt_ceiling.explain": :test]]`.

- [ ] Tests (fixture project, real compile): counts per callee; tag definition row; a call moved between two
  tags fails; a new tag seeds and is listed; stale records trigger one forced compile; missing tracer error.
- [ ] Implement, pass, commit `feat: debt tags source`.

### Task 6: Deadlines

**Files:** Modify `outcome.ex` / `report.ex` (overdue), `sources/debt_tags.ex`, `runner.ex`,
`format/terminal.ex`, `format/json.ex`, the compiler (Task 4).

**Interfaces:**
- `Report.overdue :: [%{tag: target string, until: Date, days: pos_integer, reason, call_sites: n, files: [String.t], on_due: :warn | :fail}]`,
  computed with `ctx.today` / `--today`.
- Terminal and markdown-ready order: an `Overdue debt` block first, one line per tag:
  `<Callee> was due <until> (<days> days ago): <reason>. <n> call sites in <files>.`
- `on_due: :fail` (tag, or config `deadlines: [on_due: :fail]`; the tag wins) makes the debt-tags rule
  `:fail` while the overdue tag has any call site left, with note `<Callee> is overdue (on_due: :fail)`.
- JSON: top-level `"overdue"`.
- The compiler prints, for every call site of an overdue tag in files just compiled:
  `debt: <Caller> calls <Callee>, overdue since <until> (<days> days): <reason>.`

- [ ] Tests: `--today` before and after a deadline; warn vs fail; tag overrides config; JSON and terminal
  output exact; compiler overdue lines.
- [ ] Implement, pass, commit `feat: debt deadlines`.

### Task 7: Install path, prod safety and overhead

**Files:** README, `test/e2e_debt_tags_test.exs` (tag `:e2e`), `docs/superpowers/specs/…` section 10 notes
(spike results).

- [ ] A fixture project depending on the package by path (`only: [:dev, :test], runtime: false`) with the
  README's guarded snippet:
  ```elixir
  compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
  elixirc_options: [tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])]
  ```
  compiles and runs `mix debt_ceiling` in test, and `MIX_ENV=prod mix compile` succeeds (Review Focus 2).
- [ ] End to end in throwaway git repos: tag a function with callers → seed; add a call on a branch →
  compile warning + `--check --base main` fails; remove a call → fall written.
- [ ] Measure overhead (cold and one-file compile, with and without the tracer and compiler) on the
  fixture and on a large real project if one is available locally (copy, never modify it); record the
  numbers in the README and spec 10.
- [ ] Commit `test: debt tags end to end; docs: install and overhead`.
