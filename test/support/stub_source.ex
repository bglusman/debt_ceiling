defmodule DebtCeiling.Test.StubSource do
  @moduledoc """
  A source whose findings live in the checkout it is given (test-only).

  It reads `<ctx.root>/stub_findings.exs`, which evaluates to a map from rule name to a list of finding
  keyword lists (`[file: "lib/a.ex"]`, optionally with `key:`, `message:`, `scope:`, `data:`). A missing
  file or rule name means no findings; `{:error, message}` makes the source fail with that message;
  `:changed_files` yields one finding per entry of `ctx.changed_files` (none when it is `nil`), so a test
  can see what the runner put in the context; `{:raw, term}` returns `term` itself from `findings/2`, for
  testing malformed returns. Each commit therefore carries its own findings.

  Every call sends `{DebtCeiling.Test.StubSource, :findings, rule_name, root}` to the calling process, so
  a test can see which checkouts the source ran on.

  The policy comes from the rule's `policy:` (default `:ceiling`), so one stub serves every policy.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Finding}

  @file_name "stub_findings.exs"

  @impl true
  def id, do: :stub

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def findings(%Context{root: root, rule: rule} = ctx, _opts) do
    send(self(), {__MODULE__, :findings, rule.name, root})
    path = Path.join(root, @file_name)

    entries =
      if File.regular?(path) do
        {map, _binding} = Code.eval_file(path)
        Map.get(map, rule.name, [])
      else
        []
      end

    case entries do
      {:error, message} ->
        {:error, message}

      {:raw, term} ->
        term

      :changed_files ->
        {:ok, Enum.map(ctx.changed_files || [], &finding(rule.name, file: &1))}

      list when is_list(list) ->
        {:ok, Enum.map(list, &finding(rule.name, &1))}
    end
  end

  defp finding(rule, fields) do
    Finding.new(Keyword.merge([rule: rule, kind: :stub, message: "stub finding"], fields))
  end
end
