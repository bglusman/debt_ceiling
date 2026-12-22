defmodule DebtCeiling.Sources.DebtTags do
  @moduledoc """
  Counts the calls of code tagged as debt (see `DebtCeiling.Tags`), with a ceiling for each tagged
  function or module.

      [rules: [debt_calls: [source: :debt_tags]]]

  It reads what `DebtCeiling.Tracer` recorded when the project compiled, so the project needs the
  tracer, and the rule runs in an environment that has it. The `:debt_ceiling` compiler
  (`Mix.Tasks.Compile.DebtCeiling`) warns about new calls by this rule's baseline; it follows the first
  rule with this source, so a project needs only one.

  Options:

    * `count_macro_generated:` - `false` leaves out calls that a macro generates with `generated: true`
      or `location: :keep` (default `true`).

  The policy is always `:ceiling` and `group_by:` always the tagged code: a call moved from one tag to
  another is a rise.

  ## What it counts

  One finding for each call in the rule's files, with the key `[file, caller, callee]`, and one for each
  tag, with the key `[file, "(tag)", callee]`. The tag's own finding keeps its ceiling when nobody calls
  the code, so the first new call is a rise; a total is thus the calls plus one. A tag in a dependency's
  own code counts from its first call on; tag it in `debt_tags:` to refuse that one too.

  Only files that Mix compiles are read: a `.exs` file (a script or a test) is never counted, whatever
  the rule's `paths:`. A `.ex` file that the current environment does not compile (`test/support` in
  `:dev`, say) fails the rule, as its calls are unknown.

  ## Records that are not current

  A file's record must be of the file's content now. When one is not (`_build` came from a CI cache,
  say), the project is compiled once more with `--force`; the rule fails if that does not help. A file
  that rescues the failure of one of its own modules never has a complete record, and costs a forced
  compile on every run.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Finding, Join}
  alias DebtCeiling.Sources.DebtTags.Project
  alias DebtCeiling.Sources.OptionChecks
  alias DebtCeiling.Tags.Tag

  @impl true
  def id, do: :debt_tags

  @impl true
  def default_policy, do: :ceiling

  @impl true
  def policies, do: [:ceiling]

  @impl true
  def needs, do: :compiled

  @impl true
  def option_keys, do: [:count_macro_generated, :group_by]

  @impl true
  def file_glob(_opts), do: "**/*.ex"

  @impl true
  def validate_opts(opts) do
    column = Join.group_column()

    with :ok <- check_group(Keyword.get(opts, :group_by, column), column),
         :ok <- check_generated(Keyword.get(opts, :count_macro_generated, true)),
         :ok <- OptionChecks.check_string(opts, :message) do
      {:ok, Keyword.put(opts, :group_by, column)}
    end
  end

  defp check_group(column, column), do: :ok

  defp check_group(other, column) do
    {:error,
     "group_by is always #{column} (the tagged callee) for debt tags, got: #{inspect(other)}"}
  end

  defp check_generated(flag) when is_boolean(flag), do: :ok

  defp check_generated(other),
    do: {:error, "count_macro_generated must be a boolean, got: #{inspect(other)}"}

  @impl true
  def explain(opts) do
    generated =
      if Keyword.get(opts, :count_macro_generated, true),
        do: "Calls that a macro generates count.",
        else: "Calls that a macro generates do not count (count_macro_generated: false)."

    Enum.join(
      [
        "Counts each call of a function or module tagged with @doc debt:, @moduledoc debt: or " <>
          "debt_tags:, and each tag once, with a ceiling for each tag.",
        generated,
        "Not counted: calls from the tagged module itself, dynamic calls, and files Mix does not " <>
          "compile (.exs)."
      ],
      "\n"
    )
  end

  @impl true
  def findings(%Context{} = ctx, opts) do
    with {:ok, opts} <- validate_opts(opts),
         {:ok, %{records: records, tags: tags, own: own}} <- Project.read(ctx) do
      sites = Join.call_sites(records, tags, opts)
      called = MapSet.new(sites, & &1.callee_tag.target)

      declared =
        for {_target, tag} <- tags,
            tag.source == :config or module(tag.target) in own or tag.target in called,
            uniq: true,
            do: tag

      {:ok,
       Enum.map(sites, &call(&1, ctx.rule.name)) ++
         (declared
          |> Enum.map(&tag(&1, ctx.rule.name, ctx.root))
          |> Enum.sort_by(& &1.key))}
    end
  end

  defp call(%{callee_tag: tag, at: at} = site, rule) do
    # The line is of the file the call is written in.
    {line, place} =
      case at do
        nil -> {site.line, ""}
        {file, line} -> {nil, " (at #{file}:#{line})"}
      end

    Finding.new(
      rule: rule,
      kind: :debt_call,
      file: site.file,
      line: if(line != 0, do: line),
      key: Join.site_key(site),
      scope: site.caller,
      message: "calls #{Join.callee_name(tag.target)}#{place}, tagged as debt: #{why(tag)}"
    )
  end

  defp tag(tag, rule, root) do
    [file | _] = key = Join.tag_key(tag, root)

    problems =
      if tag.problems == [],
        do: "",
        else: "; the tag has problems: #{Enum.join(tag.problems, "; ")}"

    Finding.new(
      rule: rule,
      kind: :debt_tag,
      file: file,
      line: tag.line,
      key: key,
      message: "#{Join.callee_name(tag.target)} is tagged as debt: #{why(tag)}#{problems}"
    )
  end

  defp why(%Tag{reason: reason, instead: instead}) do
    reason = if reason, do: one_line(reason), else: "no reason given"
    if instead, do: "#{reason} (use #{one_line(instead)})", else: reason
  end

  # A heredoc has line breaks.
  defp one_line(text), do: text |> String.split() |> Enum.join(" ")

  defp module({module, _fun, _arity}), do: module
  defp module(module), do: module
end
