> This is the design as first written. The README and the guides are the authority; where they differ from
> this file, they are right.

# debt_ceiling for Elixir: design

Status: draft for the owner's approval. Written 2026-12-18; revised 2026-12-21 after two independent
critiques (Gemini Neon and Gemini Helium, each running its own experiments on Elixir 1.20.5 / OTP 29).
Owner: Brian Glusman. Calls marked **(builder's call, made)** were made while writing this down and are
open to correction; everything else was decided by the owner or is forced by an experiment (cited as
"verified").

## 1. Intent

`debt_ceiling` is a public Hex package that keeps technical debt in an Elixir project from growing, and
makes it shrink on purpose. Its core is a ratchet: for each rule, the amount of debt may fall but never rise.
Everything else (Credo checks, structure analysis, git history, debt declared on functions) is a source of
findings that feeds the ratchet or an advisory.

The name comes from the owner's earlier Ruby gem; this is a new Elixir package, not a port, and the Ruby
code is not touched.

### Why

- Teams want "ignore existing issues, refuse new ones" and have asked for it for years. Elixir has pieces:
  `mix credo diff` reports issues new relative to a git ref but keeps no committed baseline; Boundary
  tolerates listed legacy references (`dirty_xrefs`) but has no count that may only fall; Dialyxir's ignore
  file and `mix xref graph --fail-above` are fixed thresholds; Reach and ex_dna have per-tool baselines.
  ESLint (bulk suppressions), RuboCop (rubocop-gradual), PHPStan and Shopify's packwerk show the ratchet
  model works and is wanted.

### Success

1. The package runs on a Phoenix app and on a large umbrella, in place of ad-hoc ratchet scripts.
2. Adoption beyond the author's own projects, and a positive reception when it is announced on ElixirForum.
3. It is useful first and fun second; the fun must never cost usefulness.

## 2. Goals, non-goals, anti-goals

Goals:

- One engine with three policies (ceiling, ledger, signal) and three tiers (hard, reviewed, advisory).
- Any source can feed it through a small behaviour: "measure, then compare".
- Debt declared on code (`@doc debt: ...`), counted at its call sites by the compiler, with warnings when
  new debt is incurred: soft deprecation with a deadline.
- One CI job and one sticky PR comment for every rule, plus JSON for agents.
- A one-command start (Igniter installer) that seeds baselines and writes the CI workflow.
- No hard dependencies; every adapter optional.

Non-goals:

- Not a linter. It writes few checks of its own (pattern counters, debt tags, cycles, shapes); it
  baselines other tools' findings.
- Not a code-quality grade.
- Not an auto-fixer in 0.1.0 (a later `instead:`-driven rewrite is possible; section 11).
- No debt declared in code comments; debt is declared as doc metadata (section 6.5).

Anti-goals (a failure even if it works):

- Noise: a default configuration that reports what a senior reviewer would wave off.
- Friction: needing to fix existing debt before adopting a rule or a debt tag, or hand-editing baseline
  files after every improvement.
- A slower build that people notice: the compile tracer must have a measured, published overhead.
- Downloads or dependencies the user did not ask for (nothing is fetched at run time).
- Rises that can be hidden: running the update command must never be a way to raise a ceiling unseen.
- Breaking a production build: nothing the installer adds may run outside the environments the
  dependency is installed in.

## 3. Constraints

- Public, MIT licence, from day one. Written fresh from these ideas; no files are copied from
  any other repository.
- Repository: `github.com/bglusman/debt_ceiling`, new `main` branch; the Ruby code is left alone (section 9).
- Installed as `{:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false}`. Production code must not
  need it to compile. `@doc debt:` is plain doc metadata, inert without the package (verified: it survives
  `@doc false` and `@moduledoc false` in either order, with no warning, and reads back with
  `Code.fetch_docs/1`).
- **Elixir 1.17 to 1.20, each tested separately in CI (owner's decision, 2026-12-22; was 1.18+).** Elixir's
  built-in `JSON` is new in 1.18, so the JSON report has a small encoder of its own and the package still has
  **no hard dependencies**.
  `igniter` is the only `optional: true` dependency (its installer task uses a compile-time macro).
- Adapters for optional tools (Credo) are compiled unconditionally and check for their tool at run time.
  A compile-time `Code.ensure_loaded?/1` guard does not work (verified: Mix's code-path pruning hides an
  undeclared tool while the package compiles, and a declared `optional: true` tool added later does not
  trigger a recompile of the package). Adapter modules use `@compile {:no_warn_undefined, [...]}`.
- Nothing is downloaded at run time. Tools the user wants are dependencies the user declares.

## 4. Approaches considered

| Approach | Trade-off | Verdict |
| --- | --- | --- |
| One package, optional adapters | one install, one config, no hard dependencies | **chosen by the owner** |
| Core package plus one package per adapter (`debt_ceiling_credo`, ...) | cleanest dependencies, but more to release and to find; none of the adapters needs a hard dependency | not chosen |
| Build on Credo or Reach | reuse their baselines, but neither can hold ledgers, signals or debt tags | dropped |

Structure checks: run Reach (out of process) or compute cycles and shapes natively. **Native, for 0.1.0
(builder's call, made).** Verified: Reach 2.8.4 requires Elixir 1.18+, pulls five packages, and its
coupling output lists each cycle's modules without edges, so filtering edges that exist only in typespecs
already needs a separate AST pass. A native pass over the
AST (references outside typespecs, Tarjan's strongly connected components, literal map key sets) has no
dependencies, runs offline, sees cross-app cycles in an umbrella, and avoids a hidden download. A Reach
adapter for its dataflow smells can come later, as an explicit dependency (section 11).

Also considered and rejected: a single weighted score as the gate. Debt moves between files and the
weights become the arbiter; an earlier coupling prototype's composite scores did not predict which
refactors a team kept, and complexity scores added nothing beyond file size.

## 5. Concepts

- **Finding**: one occurrence of debt. Fields: `rule`, `kind`, `file` (relative to the project root),
  `line` (display only), `key` (the ceiling key; defaults to `[file]`), `scope` (enclosing
  `{module, function, arity}`, or `{module, :body}` for code in a module body), `message`, `fingerprint`,
  `data` (source-specific map).
- **Fingerprint**: identity stable across unrelated edits: rule + file + scope + a hash of the normalised
  finding text (no line numbers, and numbers in tool messages replaced, so "complexity 14" and
  "complexity 15" match) + an occurrence index within that scope. A source may supply its own (a cycle's
  fingerprint is its sorted module list; a shape's is its sorted key set).
- **Source**: produces findings for a checkout (section 6.4).
- **Rule**: a source plus options, a policy, a tier and path filters. Has a name (`config_reads`). A rule's
  `paths:` replaces the project's default paths; `exclude:` adds to the project's excludes.
- **Policy**: how findings become pass, review or fail: ceiling, ledger or signal (section 6.2).
- **Tier**: what a violation of the policy does: **hard** (fails), **reviewed** (passes, named in the
  comment for the reviewer), **advisory** (reported only).
- **Pack**: a named set of rules shipped with the package, enabled in config (section 6.8).

## 6. Design

### 6.1 Commands

- `mix debt_ceiling`: local check. Compiles (section 6.5, "Who compiles"), runs every enabled rule, prints a
  report, exits non-zero on a `:fail`. Rewrites baseline rows when they differ from the counts and the
  rule's total did not rise (so a fall is kept, and rows follow moved code), and prints each file it
  changed (`Updated .debt_ceiling/config_reads.txt (14 -> 12). Commit this change.`). Never raises a total.
- `mix debt_ceiling --check`: CI mode. Writes nothing tracked. Fails on a `:fail`, and when the committed
  file is not the count: a total above the counted total (a fall nobody committed), rows that differ at the
  same total, a reviewed rule's rise over the file, or no committed baseline (section 6.2).
- `--base <ref>`: compares with the base side (section 6.2, "The base side"). Ledger rules compute their
  "before" from the same commit.
- `mix debt_ceiling.update [--rule NAME]`: rewrites baselines to the current counts, including a rise
  (for a reviewed rule, or a hard one with an `allow_rise:` that covers it); `--base` reports any rise it wrote.
  Overwrites a baseline file that holds git conflict markers without parsing it.
- `mix debt_ceiling.report --format terminal|json [--base REF] [--out PATH]`. JSON is written only
  with `--out`, so compiler output on stdout cannot corrupt it.
- `mix debt_ceiling.explain RULE`: the rule's message, what it counts, and the source's explanation.
- `mix igniter.install debt_ceiling`: writes `.debt_ceiling.exs` with the recommended pack, adds the
  compiler and tracer to `mix.exs` guarded by environment (section 6.5), seeds baselines, writes the CI
  workflow. Handles umbrellas and existing `compilers:` and `tracers:` (Phoenix's `:phoenix_live_view`,
  Boundary's tracer).
- The Mix tasks declare `preferred_envs` of `:test` (section 6.5, "Who compiles").
- Later: `mix debt_ceiling.dig` (history over commits; section 11).

### 6.2 Policies

**Ceiling.** Findings are counted per key: the file path by default, or a composite key. The gate is the
rule's **total**: a total above the baseline's total is a violation, and the message names the keys whose
rows rose. Per-key rows explain a rise and are kept current by local runs; they are not separate gates, so
moving occurrences between files or renaming a file passes, and adding one does not (a documented
property, not a bug). A per-file cap such as "at most 600 lines per module" is a signal with a threshold,
not a ceiling. Used for "one way to do X" rules, Credo issues and debt-tag call sites. A source that measures
(lines over a limit, say) gives its findings a `count`, which the row sums.

**Ledger.** Findings are compared one by one, by fingerprint, between the base side and HEAD, and
reported as new, changed (same fingerprint, different data), resolved, or already on the base. Only new
(and, optionally, changed) findings count as violations. The base side is computed by running the source
on a temporary `git worktree` of the base commit, always with **HEAD's** `.debt_ceiling.exs`, removed in an
`after` block (and `git worktree prune` on start, for a crashed run); results are cached under
`_build/debt_ceiling/cache` by base tree hash, source version and a hash of the rule's options. Ledger
sources read only source files (`needs: :source`); no base compile. Optionally scoped to findings that
touch the PR's changed files (`scope: :changed`, the default for the structure pack).

**Signal.** A measurement compared with a threshold, not a baseline: a rank (top share of files by size and
fix commits), a deadline (`until:` dates), later an age or lag. Advisory by default. Signals do not fail a
PR for a change it did not make, with one opt-in exception the owner chose: a missed debt deadline with
`on_due: :fail` (6.5, "Deadlines").

**The base side** (`--base REF`). Verified failure to avoid: comparing with a base that lowered its ceiling
after the branch was cut looks like a rise in the PR. So:

- In CI, HEAD is the PR's merge ref (the PR merged with the current base; the workflow checks that
  `HEAD^1` is the base's current commit). The base side is that commit: counted totals at HEAD are compared
  with the baseline totals committed there.
- Locally, HEAD is the branch. The base side is the merge base of `REF` and HEAD, and the report warns when
  the branch is behind `REF`.

**Rule and tag lifecycle under `--base`.** A rule with no baseline on the base side is **new**: its first
baseline is accepted and listed in the comment ("new rule `config_reads`: 14"). A rule removed, or whose
options or paths changed in `.debt_ceiling.exs`, is listed at the top of the comment for the reviewer. The
same holds for debt tags (6.5): a tag absent on the base side seeds its callee's ceiling.

**Outcomes and exit codes.** Each rule yields `:pass`, `:review` or `:fail`. The exit code is non-zero only
for a `:fail`: a hard violation, a hard source that failed, an overdue tag with `on_due: :fail`, or under
`--check` an uncommitted fall, a stale file (rows that differ from the counts at the same total) or, for
a reviewed rule, an uncommitted rise (a rise over the committed file: the diff would show nothing, and the
committed file would stop being the count; an advisory rule's rise still passes, a hard rule's fails as it
does). The note names up to ten rows that changed. A hard rule has a per-PR override of one kind only: a PR that cannot keep a
hard total changes the rule (narrows it, adds an `exempt_marker`, moves it to reviewed) or raises the
baseline with `update` and gives the rule an `allow_rise: [to: n, reason: r]`. Either change is shown to the
reviewer by `--base`. Moving a rule to reviewed loosens it for good; `allow_rise:` does not: a rise against the
base side with the rule's total at most `to` is a `:review` (a note names the base total, the new total,
`to`, what is left and the reason), above it a `:fail` (the note says by how much), and a base total that
has reached `to` makes the note say that the option allows nothing and can go. For a rule with groups it is
a rise of the total that is allowed, never a move between groups: the groups' rises over their base totals
(a group the base lacks rises from 0) together must fit in `to` minus the base total, or the rule fails and
the note names the groups. `to` stays a cap that several pull requests may use up (a migration in steps),
so the room is open to every pull request until the line is deleted; to make that visible, every `--base`
run notes each rule whose allowance still has room, with what is left, whether or not anything rose.
`applied` in the report is true only when the allowance is why the rise did not fail. It is for hard ceiling rules only (a rise of
another rule is never refused, and the others have no ceiling), and it excuses nothing but a rise against the
base side: not a rise over the committed baseline (a plain run refuses it until `update` writes it), an
uncommitted fall, a missing baseline, an error, or an overdue tag. Adding it or raising `to` is listed under
`--base` as `raised_allowances`; lowering or removing it is not.

### 6.3 Sources in the first release

1. **Pattern counters** (built in). Declarative "this concern has one way to do it" rules, evaluated on the
   **AST only** (`Code.string_to_quoted_with_comments/2`, with alias and import tracking), so counts do not
   depend on how the project compiles or whether the tracer is configured (verified: a tracer-based count
   would also see calls that `use Ecto.Repo` or `Logger` expand into).

   ```elixir
   config_reads: [
     pattern: {:call, Application, [:get_env, :fetch_env, :fetch_env!]},
     allowed_in: ["lib/my_app/config.ex"],
     message: "Read configuration through MyApp.Config.get/1.",
     exempt_marker: "# seam:",
     tier: :hard
   ]
   ```

   Pattern forms: remote call (module and function names, any arity or a given arity), module reference,
   struct use, module attribute, and `match:` with a quoted pattern; `pattern:` may also be a list of these
   (a node several match is one finding), and `except:` leaves out the nodes it matches and what is inside
   them. `exempt_marker` sanctions an occurrence
   whose line, or the line above, carries the comment. A separate `source: :regex` rule counts a regular
   expression in files matching a glob, for text the AST cannot see (an object name in a SQL string). Both
   are needed for success criterion 1.

2. **Debt tags** (built in; section 6.5).

3. **Credo adapter** (optional; the user declares `credo`). Runs **Credo in a subprocess**:
   `mix credo --format json --config-name debt_ceiling --mute-exit-status`, from the project root, and
   parses the JSON. The checks come from a `debt_ceiling` config profile in the project's `.credo.exs`
   (the installer adds one that inherits the default profile), so any check (Credo's own, Jump's,
   credo_deprecate's, a team's) can be enabled for baselining without changing what `mix credo` reports.
   A subprocess avoids three verified problems with calling `Credo.run/1` in process: it crashes unless
   Credo's application is started, it prints its report to stdout, and it cannot run checks the config
   disables. Each issue becomes a finding: key = its file; scope parsed from Credo's string scope
   (`"MyApp.Mod.fun"`); fingerprint from check, file, scope and the number-normalised message. A module-level
   issue counts against its file. Credo's own `# credo:disable-for-...` comments are honoured by Credo
   before the adapter sees anything. `.debt_ceiling.exs` paths filter the parsed issues; `.credo.exs`
   `files:` decides what Credo reads. Supports `credo ~> 1.7`; an integration test pins the JSON shape.

4. **Runtime cycles** (built in, ledger, advisory). One AST pass per file builds each module's references
   outside typespecs (`@spec`, `@type`, `@typep`, `@opaque`, `@callback`, `@macrocallback`), with aliases
   resolved: remote calls, captures, struct uses, `use`, `import`, `require`, `@behaviour`. Tarjan's
   algorithm finds the strongly connected components; each one of two or more modules is a cycle. A cycle
   that exists only because a context enqueues its own Oban worker and the worker calls back is dropped,
   through a named, documented option on by default when Oban is a dependency (`drop_worker_pairs: true`).
   The worker test is conservative (a false "worker" would hide a real cycle): a module is a worker when its
   `use` resolves, through aliases bound at the module's top level, to `Oban.Worker` or `Oban.Pro.Worker`, or
   to a project module whose every `__using__` clause ends in a quote that itself uses one of those; a name
   bound twice, or a sibling module of the same name, means no worker. The whole project is one graph, so
   in an umbrella cross-app cycles are found too.

5. **Fixed-shape maps** (built in, ledger, advisory). The same literal atom-keyed map key set (at least
   three keys) built by hand in **three or more distinct files**, suggesting a struct with a `@type`.

6. **Hotspots** (built in, signal, advisory). Reads `git log -M --numstat --no-merges` over a window
   (default 90 days, measured from `--today` when given). Score = percentile rank of the file's line count
   plus percentile rank of its fix commits in the window, equal weight; ties broken by lines. The riskiest
   share (default 10%) among the PR's changed files is listed. A fix commit is one whose subject is a
   Conventional Commit `fix` (with or without scope or `!`), also when led by tracker keys such as
   `ABC-1234 - fix(edi): ...`, `[ABC-12]`, or two keys; the pattern is configurable. When no commit in the
   window matches, the report says so (a shallow clone, or another commit style) instead of silently
   ranking by size alone. Renames are followed.

Later sources (section 11): Reach's dataflow smells, ex_dna clones, `mix xref` compile-connected edges,
`mix hex.outdated` and `mix hex.audit`, Boundary violations, connascence pairs, coverage and mutation
survivors.

### 6.4 Plugin contract

```elixir
defmodule DebtCeiling.Source do
  @callback id() :: atom()
  @callback findings(DebtCeiling.Context.t(), opts :: keyword()) ::
              {:ok, [DebtCeiling.Finding.t()]} | {:error, term()}
  @callback default_policy() :: :ceiling | :ledger | :signal
  @callback version() :: pos_integer()
  @callback needs() :: :source | :compiled
  @callback explain(opts :: keyword()) :: String.t()
  @optional_callbacks default_policy: 0, version: 0, needs: 0, explain: 1
end
```

`Context` carries the project root (sources read relative to it, never `File.cwd!/0`), the file set after
path filters, the changed files (when `--base` is given), the debt-tag manifest, and a cache directory.
A signal source returns findings whose `data` holds the measurement; the policy compares. A source that
fails is reported as failed in the output, with its error, and never counts as "no debt". A source whose
tool is missing fails with a message naming the dependency to add.

The rule keys `allowed_in:` and `exempt_marker:` are common to the sources that read files: the runner
removes the allowed files from the file set and drops the findings on exempt lines, so a source does
nothing for them (the pattern source takes both keys itself and the regex source `allowed_in:`, and debt
tags refuse them). What a marker exempts is one module's, `DebtCeiling.Exempt`: a comment after code
exempts its line, a comment alone on its line that line and the next, whatever the source. The comments of
an Elixir file are the parser's; for another file they are found by its extension's comment starts, as
text. `Context.read_file/2` and `Context.parse_file/3` read and parse a
file with the errors the pattern source gives, and share the work between the rules of a run.

What the rules of a run share is kept in one table of the run (`Runner.Once`), keyed by the checkout's root,
so HEAD and the base side never mix: the listing of each directory (once for every glob that reaches below
its top), the text of each file and its AST for each set of parser options. The pattern source then prepares
and walks each file on its own, in several processes (`ManyFiles.map`). The ASTs are what the memory goes
on: a parse is about 16 times the size of its source (94 MB of source, 6,000 files, held 1.5 GB), and the
table copies it. So the run does not keep every parse: before the rules run, each says which files it will
be given (`Once.plan/4`), a file's read and parse are kept only while a rule that has not run yet may ask
for it, and are dropped when the last of them is done. A rule that runs alone, or the last to ask for a
file, keeps nothing, as before the rules shared. What is kept never stands for more than 40 MB of source
(`@kept_limit`: some 0.6 GB of terms at the most); past it the next rule that asks parses the file again,
which is slower and never wrong. A rule that reads files itself (the regex source) plans none. A prepared
tree (pipes read as calls) was also tried as a shared result, and was no faster than preparing it again in
the pattern source's several processes, at the cost of more memory.

### 6.5 Debt tags

Declared on the code that is the debt:

```elixir
@doc debt: [
  reason: "pricing v1",
  instead: "MyApp.Pricing.quote/2",
  until: ~D[2027-06-30],
  on_due: :warn
]
def compute(product, market), do: ...

@moduledoc debt: [reason: "legacy HTTP adapter", instead: "MyApp.HTTP"]
```

Keys: `reason` (required), `instead` (a **string** naming a module or `Module.fun/arity`), `until` (a
`Date`), `strict` (boolean), `on_due` (`:warn`, the default, or `:fail`). Unknown keys and a missing
`reason` are reported (a typo such as `untill:` must not pass silently). `instead:` is a string because a
module alias in `@doc` metadata creates a compile-time dependency (verified with `mix xref graph`), which
could create the very compile-connected cycle the package exists to prevent. A module tag covers every
remote call, macro call, `use`, `import` and struct use of the module.

For code the project cannot tag (a dependency), the same tag is declared in config (not compiled code, so
modules are fine there), in credo_deprecate's shape:

```elixir
debt_tags: [
  {HTTPoison, reason: "use Req", instead: "Req"},
  {{Jason, :decode!, 1}, reason: "use MyApp.JSON.decode!/1"}
]
```

**Mechanics.** Doc metadata cannot be read while its own module compiles, so the design follows Boundary:
a tracer records, a compiler joins.

1. **Tracer.** `DebtCeiling.Tracer` records, per compiled file, the events `:remote_function`,
   `:imported_function`, `:remote_macro`, `:imported_macro` and `:struct_expansion`, with the caller's
   module, function (or `:body` when `env.function` is nil), file, and the line from `meta[:line]` (verified:
   `env.line` is the `defmodule` line for module-body code). It ignores the synthetic
   `behaviour_info/1` call from `@behaviour` and any event whose caller is `{:__info__, 1}`, ignores
   `:struct_expansion` with no enclosing function (verified: an `@spec` or `@type` naming a struct emits
   one), and records each call site once when Elixir emits both an imported and a remote event for it.
   Calls produced by a macro expansion are attributed to the caller and marked `via_macro` when `meta` says
   `generated: true` or carries `:keep`; the option `count_macro_generated:` (default `true`) can drop them.
   Records accumulate in the compiling process's dictionary keyed by file and are written on that file's
   `:stop` event to `_build/<env>/debt_ceiling/calls/`, one file per source file, with the source's
   SHA-256 and the package version; no ETS table owned by a short-lived compiler worker (verified hazard).
2. **Compiler.** `Mix.Tasks.Compile.DebtCeiling` (`@recursive true`, verified necessary for umbrella apps;
   paths resolved against the umbrella root, not `File.cwd!/0`) runs after the Elixir compiler. It no-ops
   when no `.debt_ceiling.exs` exists. It reads tags from the docs chunks of the project's modules and of
   the dependency modules that appear as callees in the call records, plus config tags; tags are cached in
   `_build/<env>/debt_ceiling/tags.etf` keyed by each `.beam` file's size and mtime, so an incremental
   compile reads only changed modules (verified cost: 44 ms for 499 modules uncached). A tagged function
   with default arguments covers every arity it accepts (verified: docs list the full arity with
   `defaults: n`, calls trace the shorter one). It implements `manifests/0`, `clean/0` and
   `diagnostics/0` (for language servers), and ignores unknown arguments (verified: `mix run` passes its
   own). When the project compiles without docs (`docs: false`), it says so once per compile, and the
   `:debt_tags` rule fails instead of finding no tags (verified: the chunk is then missing, which would
   read as zero debt and lower the baseline).
3. **`debt_calls` ceilings, one per callee.** Call sites are counted per tagged callee; each tagged callee
   has its own ceiling, keyed `path<TAB>caller<TAB>callee`. One global total would let a PR remove a call to
   one tag and add a call to another; per-callee ceilings refuse that. Calls from inside the tagged module
   itself are not counted. A tag new on the base side seeds its callee's ceiling with the existing call
   sites (6.2, "Rule and tag lifecycle"), so tagging a function with 40 callers passes and is listed in the
   comment ("new debt tag `MyApp.Pricing.compute/2`: 40 call sites"); every call added after that is a rise.
   Default tier: hard.
4. **What is not counted** (the README lists these blind spots): dynamic calls with a runtime module,
   function or argument list (`apply(var, ...)`, `struct/2`; an `apply/3` or `Function.capture/3` with
   literals is counted, read from the module's debug info after it compiles, see the debt-tags guide), code in dependencies, test files compiled by ExUnit, and any file outside the
   rule's paths (verified: under `MIX_ENV=test`, a Phoenix project also compiles `test/support`; the
   default paths exclude it).
5. **Freshness.** Before reading the records, `mix debt_ceiling` checks that the tracer is configured for
   the current environment (it fails with the fix if not), and that every file in the rule's paths has a
   record whose SHA-256 matches the file and whose package version is current. Files without a current
   record are recompiled (`mix compile --force` once); a restored CI cache with reset mtimes does not
   trigger this, because content, not mtime, decides.

**Installing it.** The installer adds both pieces only in the environments the dependency is installed in
(verified: an unguarded `compilers:` or `tracers:` entry crashes `MIX_ENV=prod mix compile`), keeping
existing entries:

```elixir
compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
elixirc_options: [
  tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])
]
```

The docs say to extend the list for custom environments (`:ci`, `:staging`).

**Warnings.** Only newly incurred debt warns: a call site whose key is not in the baseline. Existing call
sites in files just compiled get one summary line. The compiler prints its own messages (verified: Mix
prints nothing for a custom compiler's diagnostics) and returns them as diagnostics for editors:

```
debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
  Use MyApp.Pricing.quote/2. This raises its ceiling 14 -> 15; CI refuses the rise.
```

Levels (config `warnings:`):

- `:diagnostics` (default): printed, returned as warning diagnostics; the compile succeeds. The ceiling
  decides in CI.
- `:compiler`: new call sites fail `mix compile --warnings-as-errors`. Verified mechanics: Mix fails a build
  only when a compiler returns `{:error, diagnostics}`, never on a warning diagnostic or `IO.warn/2`; so the
  compiler returns `{:error, ...}` when it sees `--warnings-as-errors` in its arguments or
  `warnings_as_errors: true` in `elixirc_options`. A tag's `strict: true` does this for that tag alone.
  Documented limit (verified): `mix test --warnings-as-errors` does not pass the flag to custom compilers,
  so set `warnings_as_errors: true` in `elixirc_options` for the test environment if that is wanted.

A `@doc debt:` on a private function is dropped by Elixir with no warning (verified), so the compiler scans
the changed files' source for `@doc debt:` above a `defp` and warns.

**Deadlines** (decided by the owner). By default a missed `until:` never fails anything; it yells:

- Every call site of an overdue tag, old and new, is printed on every compile with the days overdue.
- The terminal report and the PR comment open with an "Overdue debt" block above every other section,
  naming each overdue tag, its date, its reason, its remaining call sites and the files holding them.
- The JSON output marks overdue findings without changing the exit code.

Failing on the date is opt-in, per tag or for the whole project, and the tag wins over the project:

```elixir
@doc debt: [reason: "pricing v1", until: ~D[2027-06-30], on_due: :fail]   # this tag only
# .debt_ceiling.exs
deadlines: [on_due: :fail]                                                  # every tag; a tag's :warn wins
```

With `on_due: :fail`, once the date passes `mix debt_ceiling` (and `--check` in CI) fails while the tag has
any call site left, on every PR and on a rerun of an old commit, until the call sites reach zero or someone
moves the date in a reviewed commit. The docs say this plainly, including the merge-queue effect. Config
tags take the same key. Dates compare with the run's date (UTC); `--today` overrides it for tests.

Chosen in Task 6, open to correction:

- Deadlines are for the tags the project wrote: its own modules (all apps of an umbrella) and `debt_tags:`. A
  dependency's own `until:` is shown in the new-call warning, and makes nothing overdue.
- The compiler prints only the call sites in files just compiled: one line for each file and tag, ten lines at
  most, before the new calls. The report has them all.
- The day of the deadline itself is not overdue.
- With `on_due: :fail` the rule fails whatever its tier. It is no violation: a local run still writes a fall.
- `mix debt_ceiling.update` writes the counts and does not fail for a date. A compile never does.
- A tag that may hide a mistyped deadline (a bad `until:` or `on_due:`, `on_due:` without `until:`, an unknown
  key) makes the rule `:review` while the tag has call sites, or `:fail` where `on_due: :fail` applies.

### 6.6 Configuration

`.debt_ceiling.exs` at the project root (the umbrella root in an umbrella), evaluated as Elixir, returning a
keyword list:

```elixir
[
  paths: ["lib"],                    # default: lib, and apps/*/lib in an umbrella
  exclude: ["lib/my_app_web/legacy/"],
  packs: [:structure],
  warnings: :diagnostics,
  rules: [
    config_reads: [...],             # pattern counters, as in 6.3
    credo_issues: [source: :credo, tier: :reviewed]   # checks from .credo.exs's debt_ceiling profile
  ],
  debt_tags: [...]
]
```

A rule from a pack can be overridden or disabled by name. Unknown keys are an error naming the known ones.

### 6.7 Baseline files

`.debt_ceiling/<rule>.txt`, one per ceiling rule, built to merge cleanly: a static header (`# rule:` and
`# version:` lines only), then one line per key, sorted, tab-separated key columns then the count
(`path<TAB>count`; for `debt_calls` `path<TAB>caller<TAB>callee<TAB>count`). The total is the sum of the
rows, computed on read, so there is no total line for two PRs to conflict on. A finding has a `count` (1 by
default), which a row sums; a row of 0 is kept when a finding with `count: 0` made it (a debt tag nobody
calls, whose first call is then a rise, not a new group), and there is no row for a key without findings.
The version stays 1: alpha.1 reads a file without 0 rows, and fails the rule on one with them ("count must be
a positive integer"), which is an error and never a pass. A rule at zero keeps its file with only the header,
so "zero debt" stays distinguishable from "rule deleted". A merge conflict is resolved
by `mix debt_ceiling.update`, and `--base` still guards the result. Ledgers have no file.

### 6.8 Packs and examples

- **structure** (on by default): runtime cycles and fixed-shape maps (ledger, advisory), hotspots (signal,
  advisory), and the debt tags. These are the rules the evidence backs.
- **Examples** (docs, copyable config, not packs) **(builder's call, made)**:
  - test debt through the Credo adapter with Jump's checks (no assertions, vacuous tests, weak and
    conditional assertions), with `paths: ["test"]`;

### 6.9 Output

- Terminal: grouped by tier, then rule; hard violations first, each with the fix instruction.
- Markdown: one sticky PR comment (marker `<!-- debt_ceiling -->`), sections in this order: overdue debt,
  rule and tag lifecycle changes, then one per pack; new items first, sites in changed files first, capped
  below GitHub's 65,536-character limit with "and N more". Every path, module or key from the code is
  rendered in a code span sized to its longest backtick run, padded with a space when it starts or ends with
  a backtick, newlines collapsed; the marker text is neutralised if it appears in finding text.
- JSON (`--out` only): versioned schema (`"schema": 1`), every finding with its fingerprint, key and policy
  outcome; for agents and skills.

### 6.10 CI recipe (GitHub Actions)

The installer writes one workflow:

- `on: pull_request` (never `pull_request_target`), types `opened`, `synchronize`, `reopened`,
  `ready_for_review`, and `edited` only when `github.event.changes.base` is set (a retarget). Skips drafts
  (configurable). `concurrency:` grouped per PR with `cancel-in-progress: true`, so an older run cannot
  overwrite a newer comment.
- Scan job, read-only permissions: checks out the merge ref with `filter: blob:none` and enough history for
  the base side and the hotspot window; verifies `HEAD^1` equals the base's current commit, and after a
  retarget waits for GitHub to rebuild the merge ref, failing with a clear error if it does not;
  `MIX_ENV=test mix debt_ceiling --check --base origin/<base>`; uploads the markdown and JSON reports with
  `if: always()`, so a failing scan still explains itself.
- Comment job with `pull-requests: write`, no checkout, `if: ${{ !cancelled() }}`, and skipped for PRs from
  forks (their token is read-only); it updates the sticky comment from the artifact, posts a new one if the
  update fails, then lists comments again, keeps the oldest marked comment and deletes the rest. Names any
  scan that failed. The docs describe a `workflow_run` variant for public repositories that want comments
  on fork PRs.

### 6.11 Decisions that came from the critiques

All **(builder's call, made)** unless marked verified; listed so the owner can check them in one place.

1. Native cycles and shapes instead of Reach in 0.1.0 (section 4).
2. Minimum Elixir 1.17 (owner's decision); no hard dependencies (section 3).
3. Adapters checked at run time, not compile time (verified necessary; section 3).
4. Credo in a subprocess with a `debt_ceiling` profile (6.3).
5. Pattern counters on the AST only; the tracer serves debt tags alone (6.3).
6. `debt_calls` is one ceiling per tagged callee, and a new tag seeds its own ceiling (6.5).
7. `instead:` is a string (verified hazard; 6.5).
8. No total or rise lines in baseline files; rows always current; `--check` fails only on an uncommitted
   fall (6.1, 6.7).
9. Dropped by the owner: the optional score and the `style_debt` pack (section 11).
10. Cut from 0.1.0: SARIF output, the GitLab recipe, refinancing (showing a moved `until:` beside the old
   one; it needs the base side's tags, which are not compiled), the test-debt pack (now an example).

## 7. Testing

- Property tests for the ratchet's invariants: a local run never raises a total; a fall is always written;
  `update` then `--check` passes; regenerating after a simulated merge conflict equals a clean run; `--base`
  reports every rise a committed baseline hides; a new tag or rule seeds and is listed.
- End-to-end tests against throwaway git repositories (history, merge base, merge ref, fix commits) and
  small fixture Mix projects compiled with the tracer, including a two-app umbrella (a tag in one app, a call
  in the other, a tag added later without touching the caller) and `MIX_ENV=prod mix compile` with the
  installer's guarded config.
- A fixture per verified tracer case in 6.5 (default arguments, macros, `use`, module body, `@spec` structs,
  `@behaviour`, imports emitting two events, `quote location: :keep`).
- The Credo adapter's test runs real Credo on a fixture and pins the JSON shape.
- The comment script runs against a fake `gh` that applies the workflow's own `--jq` filters.
- A mutation-testing pass on the engine before 0.1.0; each surviving mutant killed or explained.
- CI matrix: Elixir 1.17, 1.18, 1.19 and 1.20, each on its own (1.17 on OTP 25), plus macOS on the
  latest pair in a workflow of its own (GitHub often has no Mac free).

## 8. Performance budgets (builder's call, made)

- `mix debt_ceiling` (no compile needed): under 10 s on a 1,000-file project; the cycle and shape pass
  under 2 s on a 3,500-module umbrella.
- Compile tracer and compiler overhead: measured on a Phoenix app and a generated project (a cold full compile and a
  one-file change), published in the README; target under 5%.

## 9. Repository and release

- Repository `github.com/bglusman/debt_ceiling` (decided by the owner). The Ruby gem stays exactly as it
  is on `master`; the Elixir package is built on a new `main` branch, made the default branch. Known effect,
  noted by both critiques: a Gemfile that pulls the gem from git without naming a branch would follow the
  new default; the published Ruby gem is unaffected. The Ruby history already has tags `v0.1.1` and
  `v0.2.0`, so Elixir release tags are prefixed, `elixir-v0.1.0` and so on **(builder's call, made)**, and
  HexDocs `source_ref` points at them.
- README's first line: "Looking for the Ruby gem? See the [`master` branch](...)." On GitHub only: HexDocs
  leaves it out.
- README answers the questions the forum will ask: why not `mix credo diff`, Boundary's `dirty_xrefs`,
  Dialyxir's ignore file, `mix xref --fail-above`, Reach's baseline (it fingerprints `reach.check` findings
  and suppresses known ones, without a count that falls), credo_deprecate, or `@deprecated` (which warns at
  every existing call site at once and so breaks `--warnings-as-errors` immediately); measured compile cost;
  no dependencies; how it was built (with AI assistance) and how it is tested.
- Milestones:
  1. Engine (ceiling, ledger, signal), config, baseline files, pattern counters (AST and regex), terminal
     and JSON output.
  2. Debt tags: tracer, compiler, warnings, deadlines, config tags.
  3. Native cycles, shapes and hotspots; the Credo adapter; markdown output; the CI workflow; the Igniter
     installer.
  4. Real projects move over; anything they need is fixed.
  5. 0.1.0 on Hex; ElixirForum announcement.

## 10. Spikes still open

The critiques settled the first round of spikes (doc metadata, compiler diagnostics, tracer events, umbrella
recursion, docs-chunk cost). Still open:

1. Answered 2026-12-23: the tracer's and compiler's overhead. Median wall time without -> with, 7 to 9
   alternating runs, Elixir 1.20.5 / OTP 29.2, Apple M5 Max (18 cores, busy); CPU is user + system.

   | `mix compile`      | Phoenix app, about 1,200 files  | Generated project, 2,000 files |
   | ------------------ | ------------------------------- | ------------------------------ |
   | Everything         | 13.5 -> 13.0 s (CPU +6%)        | 8.6 -> 9.5 s (CPU +7%)         |
   | One file changed   | 2.69 -> 2.66 s (CPU +14%)       | 0.66 -> 1.05 s (CPU +91%)      |
   | Nothing to compile | 1.21 -> 1.57 s (CPU +27%)       | 0.50 -> 0.85 s (CPU +112%)     |

   The target of under 5% on a full compile is met in wall time on the app and missed on the generated
   project (+11%), and missed in CPU on both. What is left is one record per file, and a check of every call
   on each run. A stamp for "nothing changed" was left out: it would have to list and stat the same files, so
   it saves about 0.1 s at 2,000 files, and a stamp that is wrong hides a new call.
2. Whether the process-dictionary-per-file recording holds when the parallel compiler suspends a file
   waiting on another module (the records must stay with their file).
3. Elixir 1.17: rerun the verified cases on the minimum version.
4. Native cycles against the output of a separate advisory script on two real projects: the same cycles,
   or each difference explained.

## 11. Later

- **Dropped by the owner (2026-12-21), leaner first:** the optional "credit score" and the `style_debt`
  pack. Either can be proposed again after 0.1.0; neither is planned.
- SARIF output with `baselineState` and fingerprints, opt-in upload (it needs code scanning, which private
  repositories without GitHub Advanced Security lack); overdue tags as SARIF warnings unless
  `on_due: :fail`.
- A GitLab recipe, documented once someone runs it there.
- A Reach adapter for its dataflow smells, as a dependency the user declares (Elixir 1.18+).
- Signals: dependency lag and retired packages; compile-connected xref edges as a ledger.
- Sources: ex_dna, Boundary violations, connascence pairs, coverage, mutation survivors.
- Refinancing: base-side tags read from source by AST, so a moved `until:` shows beside the old one.
- `mix debt_ceiling.dig`: rule totals over the default branch's history, memoised in git notes.
- A rewrite driven by `instead:` (calls to a tagged MFA rewritten to its replacement, when arities match).

## 12. Left to the builder

Module layout; the fingerprint hash; the markdown layout inside each section; the JSON schema's field
names; test fixture design; the exact AST walker for references and shapes.
