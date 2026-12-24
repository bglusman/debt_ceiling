defmodule DebtCeiling.Runner.FileKeys do
  @moduledoc false
  # The rule keys `allowed_in:` and `exempt_marker:`, for a source that reads files and does not take
  # them itself (one that lists a key in `option_keys/0` does: the pattern source both, the regex source
  # `allowed_in:`). The runner takes the allowed files out of the files it gives the source, drops the
  # findings whose own file is allowed (a source may list files of its own) and the findings on exempt
  # lines, so the source does nothing for either, on HEAD and on the base side alike.
  #
  # What a marker exempts is `DebtCeiling.Exempt`'s: one meaning for every source.

  alias DebtCeiling.{Exempt, Files, Finding, Rule}

  @keys [:allowed_in, :exempt_marker]

  @doc false
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc false
  # The files that are not allowed.
  @spec allowed_out([String.t()], Rule.t()) :: [String.t()]
  def allowed_out(files, %Rule{allowed_in: []}), do: files

  def allowed_out(files, %Rule{allowed_in: globs}),
    do: Enum.reject(files, Files.glob_matcher(globs))

  @doc false
  # The findings in a file that is not allowed: a source that lists files of its own, or names another
  # file in a finding, is not stopped by the files the runner leaves out of its context.
  @spec drop_allowed([Finding.t()], Rule.t()) :: [Finding.t()]
  def drop_allowed(findings, %Rule{allowed_in: []}), do: findings

  def drop_allowed(findings, %Rule{allowed_in: globs}) do
    allowed? = Files.glob_matcher(globs)
    Enum.reject(findings, &(is_binary(&1.file) and allowed?.(&1.file)))
  end

  @doc false
  # The findings that are not on an exempt line (`DebtCeiling.Exempt`).
  @spec drop_exempt([Finding.t()], String.t(), Rule.t()) :: [Finding.t()]
  def drop_exempt(findings, root, %Rule{exempt_marker: marker}),
    do: Exempt.drop(findings, root, marker)
end
