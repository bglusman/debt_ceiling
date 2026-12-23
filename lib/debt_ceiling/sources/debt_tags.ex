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

  Mix does not compile `.exs` files (scripts and tests), so their calls are not recorded. One named in the
  rule's own `paths:` fails the rule; those in its directories are not counted, and a note gives their
  number. A `.ex` file that the current environment does not compile (`test/support` in `:dev`, say)
  fails the rule too.

  A tag in `debt_tags:` on a function that its module does not have counts nothing: a note says so.

  ## Compiling

  The project is compiled first, as `mix compile` does, with warnings that are not errors: by the Mix
  tasks before any rule runs, and by this source for a caller of `DebtCeiling.Runner.run/2`. Mix does
  that once in an Erlang VM: a program that runs the rules again after a change must first call
  `Mix.Task.reenable/1` for the compilers.

  A file's record must be of the file's content now. When one is not (`_build` came from a CI cache,
  say), the project is compiled once more with `--force`, at most once in a run. The rule fails if that
  does not help, or if an app with counted files does not have the tracer. It fails too if tags cannot be
  read because code was compiled without docs: the project's own, or that of a dependency of which the
  baseline has a tag. Other calls of a dependency without docs only get a note, as whether it has tags is
  not known. Nor are its default arguments: a tag in `debt_tags:` is then of the arity it names alone. A
  note names the function's other arities, and the rule fails if a ceiling would fall while calls of those
  are not counted. If the project does not compile, the run fails whatever the rule's tier.
  """

  @behaviour DebtCeiling.Source

  alias DebtCeiling.{Context, Files, Finding, Join}
  alias DebtCeiling.Sources.DebtTags.{Project, Unread}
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
         :ok <- check_scripts(ctx),
         {:ok, %{records: records, tags: tags, own: own, notes: notes} = read} <-
           Project.read(ctx, file_glob(opts)),
         sites = Join.call_sites(records, tags, opts),
         {:ok, unread} <- Unread.check(ctx, read, sites, opts) do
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
          |> Enum.sort_by(& &1.key)), notes ++ unread ++ skipped_scripts(ctx)}
    end
  end

  # A file named for this rule was meant to count. One that comes with a directory, or with the config's
  # own `paths:`, may be there for another rule.
  defp check_scripts(%{root: root, rule: rule}) do
    case for path <- rule.paths || [], script?(root, path), do: path do
      [] ->
        :ok

      scripts ->
        {are, them} = if length(scripts) == 1, do: {"is", "it"}, else: {"are", "them"}

        {:error,
         "#{Enum.join(scripts, ", ")} #{are} not compiled by Mix, so the calls in #{them} are not " <>
           "recorded. Remove #{them} from the rule's paths: list."}
    end
  end

  defp script?(root, path),
    do: Path.extname(path) == ".exs" and File.regular?(Path.join(root, path))

  defp skipped_scripts(ctx) do
    case length(Files.for_rule(ctx.config, ctx.rule, "**/*.exs")) do
      0 -> []
      1 -> ["1 .exs file is not counted, as Mix does not compile it"]
      n -> ["#{n} .exs files are not counted, as Mix does not compile them"]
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
