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
  tag, with the key `[file, "(tag)", callee]` and `count: 0`. The tag's own finding adds nothing to the
  total, but its row keeps a ceiling of 0 when nobody calls the code, so the first new call is a rise, not
  a new group. A tag in a dependency's own code has a row from its first call on; tag it in `debt_tags:`
  to refuse that one too.

  Mix does not compile `.exs` files (scripts and tests), so their calls are not recorded. One named in the
  rule's own `paths:` fails the rule; those in its directories are not counted, and a note gives their
  number. A `.ex` file that the current environment does not compile (`test/support` in `:dev`, say)
  fails the rule too.

  A tag in `debt_tags:` on a function that its module does not have counts nothing: a note says so.

  ## Deadlines

  A call of a tag whose `until:` date has passed is overdue. The report starts with the overdue tags, and
  `DebtCeiling.Report` has them in `overdue`. They change no status, unless `on_due: :fail` is set, in the
  tag or for all tags in `deadlines:` (the tag's own setting wins): then the rule fails, whatever its tier,
  until no call is left or the date is moved. That is no violation of the ceiling, so a local run still
  writes a fall. `mix debt_ceiling.update` writes the counts and does not fail for it.

  Today is the date in UTC, or `--today`; the day of the deadline itself is not overdue. Deadlines are for
  the tags of the project's own code and those in `debt_tags:`; a dependency's own `until:` and `on_due:` are
  not looked at.

  A tag that may be meant to have a deadline, or another one, gets a note: one with a bad `until:`, such as
  `"2027-06-30"`, a bad `on_due:`, an `on_due:` without `until:`, or an unknown key, which may be a misspelt
  one. While such a tag has calls the rule is `:review`, or `:fail` with `on_due: :fail`.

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

  alias DebtCeiling.{Context, Deadlines, Files, Finding, Join, Words}
  alias DebtCeiling.Compiler.ConfigTags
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
          "debt_tags:, with a ceiling for each tag. A tag nobody calls has a ceiling of 0.",
        generated,
        "Not counted: calls from the tagged module itself, dynamic calls, and files Mix does not " <>
          "compile (.exs).",
        "A tag of the project with until: is overdue from the day after that date (UTC) while it " <>
          "has calls. The report starts with the overdue tags. They fail the run, whatever the tier, " <>
          "only with on_due: :fail in the tag or in deadlines:."
      ],
      "\n"
    )
  end

  @impl true
  def findings(%Context{} = ctx, opts) do
    with {:ok, opts} <- validate_opts(opts),
         :ok <- check_scripts(ctx),
         {:ok, %{records: records, tags: tags, own: own, missing: missing} = read} <-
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
       Enum.map(sites, &call(&1, ctx)) ++
         (declared
          |> Enum.map(&tag(&1, &1.target in called, ctx))
          |> Enum.sort_by(& &1.key)),
       Enum.map(missing, &ConfigTags.text/1) ++
         problem_notes(declared, called, ctx) ++ unread ++ skipped_scripts(ctx)}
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

  # A tag that may be meant to have a deadline, or another one, is named, called or not.
  defp problem_notes(tags, called, ctx) do
    for tag <- Enum.sort_by(tags, &Join.callee_name(&1.target)),
        [_ | _] = problems <- [Deadlines.problems(tag)] do
      fails =
        if tag.target in called and Deadlines.on_due(tag, ctx.config) == :fail,
          do: "; with on_due: :fail, mix debt_ceiling fails until they are fixed",
          else: ""

      "the tag of #{Join.callee_name(tag.target)}#{Join.tag_place(tag, ctx.root)} has problems: " <>
        Enum.join(problems, "; ") <> fails
    end
  end

  defp call(%{callee_tag: tag, at: at} = site, ctx) do
    # The line is of the file the call is written in.
    {line, place} =
      case at do
        nil -> {site.line, ""}
        {file, line} -> {nil, " (at #{file}:#{line})"}
      end

    Finding.new(
      rule: ctx.rule.name,
      kind: :debt_call,
      file: site.file,
      line: if(line != 0, do: line),
      key: Join.site_key(site),
      scope: site.caller,
      message: "calls #{Join.callee_name(tag.target)}#{place}, tagged as debt: #{why(tag)}",
      data: Map.merge(Deadlines.call_data(tag, ctx.today), at_data(at))
    )
  end

  # Where a template's call is written, for reports to show.
  defp at_data({file, line}), do: %{at: %{file: file, line: line}}
  defp at_data(nil), do: %{}

  defp tag(tag, called?, ctx) do
    [file | _] = key = Join.tag_key(tag, ctx.root)

    # What a dependency says about its deadline is not looked at.
    problems = if tag.dependency?, do: tag.problems -- tag.deadline_problems, else: tag.problems

    problems =
      if problems == [], do: "", else: "; the tag has problems: #{Enum.join(problems, "; ")}"

    Finding.new(
      rule: ctx.rule.name,
      kind: :debt_tag,
      file: file,
      line: tag.line,
      key: key,
      count: 0,
      message: "#{Join.callee_name(tag.target)} is tagged as debt: #{why(tag)}#{problems}",
      data:
        Map.merge(
          %{reason: tag.reason, instead: tag.instead, until: tag.until},
          if(called?,
            do: Deadlines.tag_data(tag, ctx.config, ctx.today),
            else: %{overdue: false, deadline: nil}
          )
        )
    )
  end

  defp why(%Tag{reason: reason, instead: instead}) do
    reason = if reason, do: Words.one_line(reason), else: "no reason given"
    if instead, do: "#{reason} (use #{Words.one_line(instead)})", else: reason
  end

  defp module({module, _fun, _arity}), do: module
  defp module(module), do: module
end
