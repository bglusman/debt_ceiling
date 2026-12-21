defmodule DebtCeiling.BaseSide do
  @moduledoc false
  # Resolves the commit that the base side of a comparison is measured at.
  #
  # In CI, HEAD is GitHub's merge ref: its first parent is the base branch's
  # tip, and that tip is the base side. Locally, the base side is the merge
  # base of the ref and HEAD, and `behind?` says the branch lacks newer commits
  # of the ref.

  alias DebtCeiling.Git

  @type t :: %{commit: Git.sha(), mode: :merge_ref | :merge_base, behind?: boolean}

  @spec resolve(Path.t(), String.t()) :: {:ok, t} | {:error, String.t()}
  def resolve(root, ref) do
    case Git.rev_parse(root, ref) do
      {:ok, ref_sha} -> resolve_from(root, ref, ref_sha)
      {:error, "Unknown git ref" <> _} -> {:error, no_base(ref)}
      {:error, _} = error -> error
    end
  end

  defp resolve_from(root, ref, ref_sha) do
    with {:ok, head} <- Git.rev_parse(root, "HEAD"),
         {:ok, parents} <- Git.parents(root, head) do
      case parents do
        [^ref_sha, _second] -> {:ok, %{commit: ref_sha, mode: :merge_ref, behind?: false}}
        _ -> resolve_merge_base(root, ref, ref_sha)
      end
    end
  end

  defp resolve_merge_base(root, ref, ref_sha) do
    with {:ok, base} <- merge_base(root, ref),
         {:ok, ancestor?} <- Git.ancestor?(root, ref_sha, "HEAD") do
      {:ok, %{commit: base, mode: :merge_base, behind?: not ancestor?}}
    end
  end

  defp merge_base(root, ref) do
    case Git.merge_base(root, ref, "HEAD") do
      {:ok, base} -> {:ok, base}
      {:error, _} -> {:error, no_base(ref)}
    end
  end

  defp no_base(ref) do
    "Cannot find the merge base of #{ref} and HEAD; fetch more history (fetch-depth: 0) or check the ref."
  end
end
