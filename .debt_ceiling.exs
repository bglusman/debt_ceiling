# debt_ceiling checks itself. CI runs `mix debt_ceiling --check --base` on every pull request.
#
# Each rule holds the code to something the package promises: a user's bad input is an error message and
# never a crash, git runs through one module, and only the config is evaluated. A rule counts the usual way
# of writing a thing, not every way: `:os.cmd/1` would pass `system_commands`.
[
  rules: [
    bang_file_calls: [
      # Every function of File whose name ends in `!` (the config is Elixir), except those about the
      # current directory: without one Mix does not start, so it is not the user's input.
      pattern:
        {:call, File,
         for(
           {name, _arity} <- File.__info__(:functions),
           String.ends_with?(to_string(name), "!"),
           name not in [:cwd!, :cd!],
           uniq: true,
           do: name
         )},
      message:
        "Bad input is an error message, never a crash: use the version without `!` and return {:error, message}."
    ],
    system_commands: [
      pattern: {:call, System, [:cmd, :shell]},
      allowed_in: ["lib/debt_ceiling/git.ex"],
      message: "A command can be missing or slow. Use Elixir; run git through DebtCeiling.Git."
    ],
    code_evaluation: [
      pattern:
        {:call, Code,
         [
           :eval_string,
           :eval_file,
           :eval_quoted,
           :eval_quoted_with_env,
           :compile_string,
           :compile_quoted,
           :compile_file,
           :require_file
         ]},
      message: "Only .debt_ceiling.exs is evaluated. Read anything else as data."
    ],
    runtime_atoms: [
      pattern: {:call, String, :to_atom},
      exempt_marker: "debt_ceiling:ok",
      message:
        "Atoms are never freed. Match on the known strings, or use String.to_existing_atom/1."
    ],
    process_dictionary: [
      pattern: {:call, Process, [:put, :get, :delete]},
      # The compiler calls a tracer with no state to pass along, and a file's calls must stay with the
      # process that compiles it.
      allowed_in: ["lib/debt_ceiling/tracer.ex"],
      message: "Pass the value as an argument; the process dictionary hides it."
    ],
    # What is counted today is overrides for tests. Another one is for the reviewer to accept.
    application_env: [
      tier: :reviewed,
      pattern:
        {:call, Application,
         [:get_env, :fetch_env, :fetch_env!, :get_all_env, :compile_env, :compile_env!]},
      message: "Settings belong in .debt_ceiling.exs, where a user can find them."
    ],
    todos: [
      source: :regex,
      regex: ~r/\b(TODO|FIXME|HACK)\b/,
      glob: "**/*.{ex,exs}",
      message: "Do it now, or open an issue."
    ],
    # A rescue can hide a bug, but some are needed: a new one is for the reviewer to judge.
    new_rescues: [
      source: :regex,
      regex: ~r/^\s*(rescue|catch)\s*$/m,
      glob: "**/*.ex",
      policy: :ledger,
      tier: :reviewed,
      message:
        "This file has one more rescue (or catch) than before, perhaps not at this line. Check that it catches only what it means to, and that the error reaches the user."
    ]
  ]
]
