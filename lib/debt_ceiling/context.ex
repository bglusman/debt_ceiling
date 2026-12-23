defmodule DebtCeiling.Context do
  @moduledoc """
  What a source is given to find debt: the project, the rule being run and the files in scope.

  `files` are relative to `root` with `/` separators. `changed_files` is `nil` without a base, and with
  `--base` the files changed since the base side: on a merge ref (CI) the PR's commits, and locally the
  working tree's changes since the merge base, uncommitted and untracked files included. `cache_dir`
  is `_build/debt_ceiling/cache`, shared by sources: keep a source's files in a subdirectory named
  after it (the ledger's base-side cache is `cache_dir/ledger`). `once` is internal.
  """

  alias DebtCeiling.{Config, Rule}

  @enforce_keys [:root, :config, :rule, :cache_dir, :today]
  defstruct [:root, :config, :rule, :cache_dir, :today, files: [], changed_files: nil, once: nil]

  @type t :: %__MODULE__{
          root: String.t(),
          config: Config.t(),
          rule: Rule.t(),
          files: [String.t()],
          changed_files: [String.t()] | nil,
          cache_dir: String.t(),
          today: Date.t(),
          once: term()
        }
end
