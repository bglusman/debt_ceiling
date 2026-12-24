# Debt tags

A debt tag marks code that is debt, such as an old function you want people to stop calling. Each tagged
function gets a ceiling on its callers: new calls warn when they are compiled, and CI refuses a rise. The
[README](../README.md#your-first-debt-tag) shows a first tag. This guide is the rest: setup by hand, what
is counted, what is not, warnings, deadlines and cost.

## Tag the code

Tag the code that is debt, where it is:

```elixir
@doc debt: [reason: "pricing v1", instead: "MyApp.Pricing.quote/2", until: ~D[2027-06-30]]
def compute(product, market), do: ...
```

The keys: `reason` (required, a string), `instead` (a string), `until` (a `Date`), `strict` (a boolean) and
`on_due` (`:warn`, the default, or `:fail`). An unknown key, or a missing `reason`, is reported and never
silently accepted. The report names the known keys, and the rule is `REVIEW` while the tag has calls.

`@moduledoc debt: [...]` tags a module, and `debt_tags:` in `.debt_ceiling.exs` tags code the project
cannot edit, such as `debt_tags: [{HTTPoison, reason: "use Req"}]`. When both tag the same function or
module, the config's tag is used. A function with default arguments is one function with one ceiling:
with `def compute(a, b \\ 1)`, calls of `compute/1` and `compute/2` both count for `compute/2`. A config
tag may name either, but that is read from the docs: tag each arity of a function in Elixir itself or in a
package [compiled without docs](#warnings).

## Setup

The [installer](configuration.md#installation) does all of this. By hand: a tracer records the calls while
the project compiles, and a compiler warns about new ones. Both go in `mix.exs`, only in the environments
the dependency is installed in: without the condition, `MIX_ENV=prod mix compile` fails. Extend the list
for environments of your own.

In an umbrella, the dependency, the compiler and the tracer go in each app's `mix.exs`, and
`.debt_ceiling.exs` goes next to the root's. Run the tasks from the root.

```elixir
def project do
  [
    # ...
    compilers: Mix.compilers() ++ if(Mix.env() in [:dev, :test], do: [:debt_ceiling], else: []),
    elixirc_options: [
      tracers: if(Mix.env() in [:dev, :test], do: [DebtCeiling.Tracer], else: [])
    ]
  ]
end
```

In `.debt_ceiling.exs`, one rule counts the calls:

```elixir
[
  rules: [debt_calls: [source: :debt_tags]],
  debt_tags: [
    {{Jason, :decode!, 1}, reason: "raises on bad input", instead: "MyApp.JSON.decode/1"}
  ]
]
```

Run `mix debt_ceiling` and commit `.debt_ceiling/debt_calls.txt`.

The rule counts what the environment it runs in compiles, so run it in the same one everywhere. That is
`:dev` as long as nothing sets another, on your machine and in the [workflow](ci.md#continuous-integration)
alike. To count in `:test`, for `test/support` say, choose it in `mix.exs` (the root's in an umbrella),
which both follow:

```elixir
def cli do
  [
    preferred_envs: [
      debt_ceiling: :test,
      "debt_ceiling.update": :test,
      "debt_ceiling.report": :test,
      "debt_ceiling.explain": :test
    ]
  ]
end
```

A `MIX_ENV` in the environment wins over that: if your CI sets one for all its jobs, use it here too. The
report then names it below a failure, as it does when a tag is gone.

## What the rule counts

Each tagged function or module has a ceiling of its own: moving a call from one to another is a rise. The
baseline has a row for each file, caller and tagged function, and a `(tag)` row for the tag itself, which
counts 0, so a total is the number of calls:

```
lib/my_app/orders.ex	MyApp.Orders.total/1	MyApp.Pricing.compute/2	1
lib/my_app/pricing.ex	(tag)	MyApp.Pricing.compute/2	0
```

When a tag is removed or renamed, its calls are no longer counted, though they may still be there. The
report says so, also under `--base`, and does not fail for it:

```
note: gone MyApp.Pricing.compute/2 (base 3): its tag was removed or renamed, or is not compiled in this environment (or is a dependency's, no longer called)
```

For a function of a dependency, a group like this is an error when the function is still called and the
module cannot be found, for example because its `.beam` file is gone from `_build`.

Because of the `(tag)` row, a function nobody calls has a ceiling of 0, and its first new call is a rise
too. A new tag starts with the calls it has, and the report lists it. The policy is always `:ceiling`. The one option is
`count_macro_generated: false`, which leaves out calls a macro generates with `generated: true` or
`location: :keep`.

A dependency may have tags of its own; one of those counts from your first call on. To refuse that call
too, tag the function in `debt_tags:`.

A call in a template (EEx, HEEx, or a file read with `@file`) shows the template's file and line, in the
report and in the compiler's text.

### What is not counted

The tracer sees what the Elixir compiler resolves. These calls are not counted:

- calls from inside a tagged module itself;
- dynamic calls whose module, function or argument list is only known at runtime: `apply(module, :f, args)`,
  `apply(Mod, :f, [a | rest])`, `Function.capture(Mod, :f, arity)` with a variable, and `struct/2`. (With a
  literal module, function and argument list or arity they are counted, below);
- code in a module body, outside any function, in a dynamic call (`@x apply(Mod, :f, [1])`);
- on Elixir 1.18.0 to 1.18.3, an `apply/3` a macro writes, in a module that has no other `apply/3` or
  `Function.capture/3`: those versions tell the tracer nothing of it (1.18.4 and later do);
- a struct in module-body code (e.g. `@default %S{}`);
- calls in a module made with `Module.create/3`, unless it is given `__ENV__` (or another `Macro.Env`)
  in the process that is compiling the file; in a process spawned during compilation (`Task.async/1`) it
  is never counted;
- calls in code compiled during compilation with no file name (`Code.compile_string/1`);
- calls from Erlang modules (`src/*.erl`), as the tracer sees only what the Elixir compiler compiles;
- calls to `Kernel`, `Kernel.SpecialForms` and `Module` (a config tag on one is an error);
- code in dependencies, and files outside the rule's paths;
- `.exs` files: Mix does not compile scripts and tests, so their calls are not recorded. The report notes
  how many it left out; one named in the rule's own `paths:` fails the rule.

A tag in `debt_tags:` on a function that its module does not have (a typo, or a function that is gone)
counts nothing either. The report and the compiler say so.

A `.ex` file in the rule's paths that the current environment does not compile (`test/support` in `:dev`)
fails the rule, as its calls are unknown: run the task in the environment that compiles it, or leave the
file out with `paths:` or `exclude:`.

### apply/3 and Function.capture/3

`apply(MyApp.Pricing, :compute, [a, b])` and `Function.capture(MyApp.Pricing, :compute, 2)` count as a
call of `MyApp.Pricing.compute/2` when the module and function are atoms after expansion (an alias,
`__MODULE__`, a pipe into `apply/3`, `Kernel.apply/3` and `:erlang.apply/3` all are) and the arguments are
a list literal of known length, or the arity an integer; the elements may be any expressions. The call has
the line of the `apply`, and goes through the warnings, `strict:` and the report as any other. A call
inside the tagged module itself is not counted, as for the rest.

The Elixir compiler tells the tracer that `apply/3` was called, not with what, so the tracer reads the
module's debug info once it is compiled, only for a module in which such a call was seen. A module
compiled with `debug_info: false` (`@compile {:debug_info, false}`, or `elixirc_options`) that has one
cannot be read: the rule fails and says so, as a count that could not be made must not pass for zero.
Leave the file out of the rule's paths or compile it with debug info, which Mix does by default. On a
project of 2,000 modules, reading the 200 that had an `apply/3` added no measurable compile time (CPU time
within 3%, the spread between runs).

A [pattern rule](configuration.md#pattern-rules) on `{:call, Module, :fun}` counts the same calls, read
from the source, but the two do not agree on what is literal. Debt tags read the expanded code, so
`apply(@mod, @fun, [1, 2])` (module attributes) and `apply(Pricing, unquote(name), [1, 2])` in a macro's
quote, which expand to atoms, are counted. A pattern rule reads the source before expansion, and does not
see a module attribute or an `unquote` as a module or a function: it needs the atom, an alias or
`__MODULE__` written there. A pattern rule also counts a `defdelegate` to the module.

### Build records

The project is compiled first, and the rule needs a record of each file as it is now. A record also lists
the modules the file defined. When a record is missing or out of date, as with a `_build` from a CI cache,
or when a `.beam` file of a recorded module is gone, the project compiles once more with `--force`
(the compiler says which files have no current record). If
that does not help, or if an app with counted files has no tracer, the rule fails: it never counts such a
file as zero. A module that a file stopped defining, a protocol consolidated elsewhere, and a module made
with `Module.create/3` do not make it compile again on every run.

A `compile.elixir` run on its own, such as a code reloader makes, is not judged: it writes the records of
the files it compiled, and the next `mix compile` judges them. Calls it adds are not lost.

A template that a file embeds at compile time (EEx, HEEx, `@external_resource`) can go unseen in one case:
a restored cache of `_build` holds the file, and the edited template has the same size and modification
time as the one the cache was built from. Mix then sees no change and does not compile the file that
embeds it, so the edit is not counted. Run `mix compile --force` once, or touch the file.

## Warnings

The compiler warns when code starts to call tagged code:

```
debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
  Use MyApp.Pricing.quote/2. This raises its ceiling 14 -> 15; CI refuses the rise.
```

The ceiling numbers are the calls the baseline has: a function with one caller has a ceiling of 1, and one
that nobody calls has 0. In a report the group line says the same:

```
FAIL debt_calls: 2 (baseline 1)
  lib/my_app/cart.ex MyApp.Cart.price/1 MyApp.Pricing.compute/2: 0 -> 1 (line 2)
  rose MyApp.Pricing.compute/2: 2 (baseline 1): pricing v1. Use MyApp.Pricing.quote/2.
```

These lines come from a plain `mix compile`. When `mix debt_ceiling` and its other tasks compile the
project themselves, the compiler does not print the new-call, no-ceiling and overdue lines, nor a config
error, because the report has them. Errors of the compile always print.

These are warnings; a compile still succeeds. With `mix compile --warnings-as-errors`, or
`warnings_as_errors: true` in `elixirc_options`, a new call that raises the ceiling fails it if its tag has
`strict: true`, or whatever its tag if the config sets `strict: true` at the top level. A tag's own
`strict:` wins over the config. `mix test --warnings-as-errors` does not pass the switch to the compiler,
so set the option for the test environment if you want that.

The tags of code compiled with `docs: false` cannot be read (the config's still work). The compiler says
so but fails nothing for it, even if a tag is strict and warnings are errors. In `mix debt_ceiling` it is
an error of the `:debt_tags` rule until the docs are back: exit 1 for a `:hard` rule (the default), and
the baseline stays as it is. If you have a baseline but no such rule, `mix debt_ceiling` checks nothing
there, and the compiler's line is all you get.

The same goes for a package compiled without docs, once the baseline has a tag of it. If the package
itself sets `docs: false`, tag its code in `debt_tags:`. Before that, a report only notes that its tags
cannot be read, if you call it. A tag in `debt_tags:` on one arity of its function gets a note with the
function's other arities, and fails the rule when the ceiling would fall while calls of those are not
counted.

### Umbrellas

In an umbrella a ceiling is one total over all apps, so a new call may stay undecided, and fail nothing,
until a later app is compiled: compile from the umbrella's root to have every call decided. From an app's
directory, Mix compiles its dependencies with `--no-warnings-as-errors`, so a new call in one of them is
reported but does not fail that compile. Declare the apps an app calls (`in_umbrella: true`): the first
compile can miss the tags of one that is not declared, as Mix may compile it later. The next compile finds
them.

## Deadlines

A tag's `until:` is a date to be rid of the calls by. The day after, the tag is overdue. By default that
fails nothing, but it is hard to miss: the report starts with it, and names three files at most (the JSON
report has them all, in `"overdue"`).

```
Overdue debt
  MyApp.Pricing.compute/2 was due 2027-06-30 (12 days ago): pricing v1. 14 call sites in lib/my_app/cart.ex, lib/my_app/orders.ex, lib/my_app/quotes.ex and 2 more.
```

The compiler prints the calls of it in the files just compiled, old calls too, before the new calls. A
file with more than one caller gets one line, and after ten lines there is only a number:

```
debt: MyApp.Orders.total/1 calls MyApp.Pricing.compute/2, overdue since 2027-06-30 (12 days): pricing v1.
debt: 10 calls of MyApp.Pricing.compute/2 in lib/my_app/cart.ex, overdue since 2027-06-30 (12 days): pricing v1.
```

Deadlines are for the tags you write. A dependency's own `until:` is shown when you start to call its
code, and never makes a tag overdue. To hold yourself to a date, tag the function in `debt_tags:` with an
`until:` of your own.

To fail on the date, say so in the tag, or for every tag in `.debt_ceiling.exs`. The tag's own setting
wins, so `on_due: :warn` in a tag leaves it out of the project's rule:

```elixir
@doc debt: [reason: "pricing v1", until: ~D[2027-06-30], on_due: :fail]
```

```elixir
[
  rules: [debt_calls: [source: :debt_tags]],
  deadlines: [on_due: :fail]
]
```

From the day after, `mix debt_ceiling` and `--check` then fail while the tag has a call left, whatever the
rule's tier. **That is on every pull request, on the merge queue, and on a rerun of an old commit, though
none of them touched the code**, until the calls are gone or someone moves the date in a reviewed commit.
`mix debt_ceiling --today 2027-07-01` shows what will be overdue by then, and so does
`mix debt_ceiling.report --today 2027-07-01`, which writes no baseline.

| Command, with such a tag   | Baseline                                                | Exit status |
| -------------------------- | ------------------------------------------------------- | ----------- |
| `mix debt_ceiling`         | Written as without it: a call you removed stays removed | 1           |
| `mix debt_ceiling --check` | Not written, as always                                  | 1           |
| `mix debt_ceiling.update`  | Written; the rule is shown as `REVIEW`                  | 0           |
| `mix debt_ceiling.report`  | Not written, as always                                  | 0           |
| `mix compile`              | Not written, as always                                  | 0           |

An update can fail for its own reasons, such as a rise under `--base`. A compile never fails for a date,
with `--warnings-as-errors` and `strict: true` neither.

- Today is the date in UTC, so CI and every laptop agree. West of Greenwich a tag is thus overdue some
  hours before the day ends.
- A tag without calls is never overdue.
- A mistyped deadline is not taken for no deadline. The report names a tag with a bad `until:`
  (`"2027-06-30"`), a bad `on_due:`, an `on_due:` without `until:`, or an unknown key (`untill:`), and
  while it has calls the rule is `REVIEW`, or fails if `on_due: :fail` applies. In `debt_tags:` each is a
  config error.
- `on_due:` works through the rule on `:debt_tags`. Without that rule, only the compiler looks at dates.

## Changing the rules of a tag in a pull request

A pull request that changes `deadlines:`, `debt_tags:` or `strict:` in `.debt_ceiling.exs` shows under
`--base`: the report says which of these keys changed (`Changed settings (they apply to the rules on debt
tags): strict`), so a reviewer sees a weakened deadline. It informs; it never fails by itself. Reordering keys or entries is
no change.

## What it costs

The tracer and the compiler make compiling slower. In seconds, fastest run / median of 7 to 9 runs:

| `mix compile`      | A Phoenix app, about 1,200 files: without | with        | A generated project, 2,000 files: without | with        |
| ------------------ | ----------------------------------------- | ----------- | ----------------------------------------- | ----------- |
| Everything         | 11.3 / 13.5                               | 11.2 / 13.0 | 7.3 / 8.6                                 | 7.9 / 9.5   |
| One file changed   | 1.95 / 2.69                               | 2.15 / 2.66 | 0.57 / 0.66                               | 0.88 / 1.05 |
| Nothing to compile | 1.02 / 1.21                               | 1.14 / 1.57 | 0.46 / 0.50                               | 0.74 / 0.85 |

Measured on 2026-12-23 with Elixir 1.20.5 and OTP 29.2 on an Apple M5 Max (18 cores) that was busy with
other work, so differences of a few percent are noise.

- A full compile takes 5 to 9% more CPU time. On 18 cores that did not show in the Phoenix app's time; the
  generated project, which is little but calls, took about 10% longer, and 11% longer with 4 schedulers,
  as on a CI runner (20.9 to 23.2 seconds). The aim is under 5%, and this is not there yet.
- Every other `mix compile` takes 0.1 to 0.4 seconds more, by the number of files, and about 1 second more
  CPU time. It checks all calls each time, also when nothing was compiled, so that a changed baseline,
  config or tag is never missed.
- `mix debt_ceiling --check` took 1.0 / 1.3 seconds in the generated project when nothing was left to
  compile.
- After an upgrade of this package, run `mix compile --force` once: Mix does not compile the project again
  by itself, and the calls that another version recorded are not counted. Until then each compile says
  so. `mix debt_ceiling` does it by itself, for the environment it runs in.
- Production pays nothing: neither is there.

`mix help compile.debt_ceiling` has the setup and every message.
