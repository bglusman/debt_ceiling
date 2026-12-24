defmodule DebtCeiling.Compiler.Messages do
  @moduledoc false
  # The texts of the `:debt_ceiling` compiler. They are read by people and by coding agents, so each says
  # what happened, where, and what to do about it.

  alias DebtCeiling.{Baseline, Join, Words}
  alias DebtCeiling.Compiler.{Message, NewCalls}
  alias DebtCeiling.Tags.Tag

  import DebtCeiling.Words, only: [count: 2, one_line: 1, some: 1]

  @typedoc """
  The debt rule's name and tier; the tier is nil when the config has no such rule. `allow` is its
  `allow_rise:` (a hard rule's), and `total` what the rule's total would be with the new calls, which
  `allow` is compared with.
  """
  @type rule :: %{
          required(:name) => atom(),
          required(:tier) => DebtCeiling.Rule.tier() | nil,
          optional(:allow) => %{to: pos_integer(), reason: String.t()} | nil,
          optional(:total) => non_neg_integer()
        }

  @doc false
  # A call of tagged code that is not in the baseline. `fails?` makes it an error.
  @spec new_call(NewCalls.new(), rule(), boolean()) :: Message.t()
  def new_call(%{tag: tag, sites: [site | _] = sites} = new, rule, fails?) do
    text =
      "debt: #{Join.caller_name(site.caller)} now calls #{Join.callee_name(tag.target)}#{written_at(site)} " <>
        "(#{why(tag)}).\n  #{instead(tag)}#{effect(new, rule)}"

    %Message{
      text: text,
      severity: if(fails?, do: :error, else: :warning),
      places: Enum.map(sites, &(&1.at || {&1.file, &1.line})),
      reported?: true
    }
  end

  # A call a template or other generated code makes is written in a file that is not the caller's.
  defp written_at(%{at: {file, line}}), do: " at #{Words.escape_line(file)}:#{line}"
  defp written_at(_site), do: ""

  defp why(tag), do: reason(tag) <> if(tag.until, do: ", due #{tag.until}", else: "")

  defp reason(%Tag{reason: nil}), do: "no reason given"
  defp reason(%Tag{reason: reason}), do: one_line(reason)

  defp instead(%Tag{instead: nil}), do: ""
  defp instead(%Tag{instead: instead}), do: "Use #{one_line(instead)}. "

  defp effect(%{ceiling: ceiling, verdict: verdict} = new, rule) do
    case verdict do
      {:rises, total} ->
        "This raises its ceiling #{ceiling} -> #{total}#{refused(rule, false)}#{assumed(new)}"

      {:rises_at_least, total} ->
        "This raises its ceiling #{ceiling} -> #{total} or more#{refused(rule, true)}#{assumed(new)}"

      :holds ->
        "Its ceiling of #{ceiling} holds; run mix debt_ceiling to update #{baseline(rule)}." <>
          assumed(new)

      {:undecided, files} ->
        "Whether this raises its ceiling of #{ceiling} is not decided until #{some(files)} " <>
          if(length(files) == 1, do: "compiles.", else: "compile.") <>
          " If it stays undecided, add the :debt_ceiling compiler and the tracer to that app."

      {:unknown, files} ->
        "Whether its ceiling of #{ceiling} holds is not known: not every call in #{some(files)} is " <>
          "recorded."
    end
  end

  defp assumed(%{assumed: 0}), do: ""

  defp assumed(%{assumed: count}) do
    {are, files} = if count == 1, do: {"is", "file is"}, else: {"are", "files are"}

    " #{count} of its calls #{are} counted from the baseline, as #{if count == 1, do: "its", else: "their"} " <>
      "#{files} not compiled in this environment."
  end

  # A hard rule's rise is refused by CI, unless the rule's `allow_rise:` covers the rule's new total.
  # `at_least?`: the total may be higher than said.
  defp refused(%{tier: :hard, allow: %{to: to}, total: total}, at_least?) when total <= to do
    if at_least?,
      do: "; CI allows the rise up to #{to} (allow_rise), if the total stays there.",
      else: "; CI allows the rise, as the total stays within the #{to} that allow_rise allows."
  end

  defp refused(%{tier: :hard, allow: %{to: to}, total: total}, _at_least?),
    do:
      "; CI refuses the rise: the total would be #{total}, above the #{to} that allow_rise allows."

  defp refused(%{tier: :hard}, _at_least?), do: "; CI refuses the rise."
  defp refused(_rule, _at_least?), do: "."

  defp baseline(rule), do: Baseline.relative_path(rule.name)

  @doc false
  # A tag without a ceiling: just added, or the rule never ran.
  @spec unset(Tag.t(), [Join.site(), ...], rule(), atom()) :: Message.t()
  def unset(tag, sites, rule, app) do
    how =
      if rule.tier,
        do: "Run mix debt_ceiling and commit #{baseline(rule)} to set it.",
        else: "Add a rule with source: :debt_tags to .debt_ceiling.exs to give it one."

    %Message{
      text:
        "debt: #{Join.callee_name(tag.target)} is tagged as debt (#{why(tag)}) and has no ceiling " <>
          "yet: #{count(sites, "call site")} in #{app}.\n  #{how}",
      places: Enum.map(Enum.take(sites, 1), &(&1.at || {&1.file, &1.line})),
      reported?: true
    }
  end

  @doc false
  # The calls in one file of a tag whose deadline passed `days` ago. A warning whatever `on_due:` is: a
  # date fails `mix debt_ceiling`, never a compile.
  @spec overdue([Join.site(), ...], pos_integer()) :: Message.t()
  def overdue([%{caller: caller, callee_tag: tag, file: file} | _] = sites, days) do
    callee = Join.callee_name(tag.target)

    calls =
      cond do
        Enum.any?(sites, &(&1.caller != caller)) ->
          "#{length(sites)} calls of #{callee} in #{Words.escape_line(file)}"

        match?([_], sites) ->
          "#{Join.caller_name(caller)} calls #{callee}#{written_at(hd(sites))}"

        true ->
          "#{Join.caller_name(caller)} calls #{callee} (#{length(sites)} times)"
      end

    %Message{
      text:
        "debt: #{calls}, overdue since #{tag.until} (#{count(days, "day")}): " <>
          Words.reason(tag.reason) <> Words.use_instead(tag.instead),
      places: Enum.map(sites, &(&1.at || {&1.file, &1.line})),
      reported?: true
    }
  end

  @doc false
  # What stands for the overdue calls that are not printed.
  @spec more_overdue(pos_integer()) :: Message.t()
  def more_overdue(calls) do
    %Message{
      text: "debt: and #{count(calls, "more call")} of overdue tags: run mix debt_ceiling",
      places: []
    }
  end

  @doc false
  # The last line of a compile that new calls fail.
  @spec failed(pos_integer(), boolean()) :: String.t()
  def failed(count, umbrella?) do
    {verb, whose} = if count == 1, do: {"fails", "its tag is"}, else: {"fail", "their tags are"}

    "debt: #{count(count, "new call")} of tagged code #{verb} this compile: warnings are errors, " <>
      "and #{whose} strict (its own strict: true, or strict: true in .debt_ceiling.exs)" <>
      if(umbrella?,
        do:
          "\n  If an app compiled later has just lost calls, run mix compile --no-warnings-as-errors once.",
        else: ""
      )
  end

  @doc false
  # The summary of the calls the baseline covers, for the files just compiled.
  @spec known(pos_integer()) :: String.t()
  def known(count),
    do: "debt: #{count(count, "known call site")} of tagged code in files just compiled"

  @doc false
  # A doc tag with unknown keys or bad values. Its file is unknown on Elixir 1.17 for a module compiled
  # with `deterministic: true`.
  @spec tag_problems(Tag.t(), Path.t()) :: Message.t()
  def tag_problems(tag, root) do
    file = Join.tag_file(tag, root) || tag.file

    message =
      problem(
        "the tag of #{Join.callee_name(tag.target)}#{Join.tag_place(tag, root)} has problems: " <>
          Enum.join(tag.problems, "; ")
      )

    if file, do: %{message | places: [{file, tag.line || 0}]}, else: message
  end

  @doc false
  @spec private_tag(String.t(), pos_integer(), String.t()) :: Message.t()
  def private_tag(file, line, name) do
    %Message{
      text:
        "debt: @doc debt: on the private #{name} (#{file}:#{line}) has no effect: Elixir drops the " <>
          "docs of private functions. Tag a public function or the module.",
      places: [{file, line}]
    }
  end

  @doc false
  # Files whose calls are unknown: never silently zero.
  @spec unrecorded([String.t(), ...]) :: Message.t()
  def unrecorded(files) do
    have = if length(files) == 1, do: "it has", else: "they have"

    problem(
      "the calls in #{count(files, "file")} are not counted, as #{have} no current call record: " <>
        "#{some(files)}. Run mix compile --force, and check that DebtCeiling.Tracer is in " <>
        "elixirc_options[:tracers] for this environment."
    )
  end

  @doc false
  # After an upgrade of this package Mix compiles nothing of the project again, so this is said on each
  # compile until someone does. `mix debt_ceiling` does it too, but in the environment it runs in.
  @spec other_version(pos_integer()) :: Message.t()
  def other_version(count) do
    problem(
      "the calls in #{count(count, "file")} are not counted, as another version of debt_ceiling " <>
        "recorded them. Run mix compile --force once in this environment."
    )
  end

  @doc false
  # Files the tracer failed on, with what went wrong.
  @spec dropped([{String.t(), [String.t(), ...]}, ...]) :: Message.t()
  def dropped([{_file, [_ | _]} | _] = files) do
    {errors, advice} = DebtCeiling.Calls.describe_errors(Enum.map(files, &elem(&1, 1)))

    problem(
      "some calls in #{count(files, "file")} are not counted, as DebtCeiling.Tracer failed on them: " <>
        "#{some(Enum.map(files, &elem(&1, 0)))} (#{errors}). #{advice}"
    )
  end

  @doc false
  # The project's own modules without docs: their tags cannot be read. `modules` is `:all` when no
  # module of the app has docs.
  @spec no_docs(atom() | String.t(), [module(), ...] | :all) :: Message.t()
  def no_docs(app, :all),
    do:
      problem(
        "docs are disabled for #{app}; debt tags cannot be read. Turn docs on in its elixirc_options " <>
          "for this environment, or comment out the :debt_tags rule in .debt_ceiling.exs",
        :error
      )

  def no_docs(app, modules) do
    problem(
      "docs are missing for #{some(Enum.map(modules, &inspect/1))} in #{app}; debt tags cannot be " <>
        "read. Compile #{app} with docs: remove docs: false from its elixirc_options if it is " <>
        "there, then run mix compile --force",
      :error
    )
  end

  @doc false
  # The same for a dependency with tags in the baseline.
  @spec no_package_docs(String.t(), [module(), ...]) :: Message.t()
  def no_package_docs(package, modules) do
    problem(
      "docs are missing for #{some(Enum.map(modules, &inspect/1))} in #{package}; debt tags cannot be " <>
        "read, and the baseline has some of #{package}'s. With docs: false in its own mix.exs, tag the " <>
        "code in debt_tags: in .debt_ceiling.exs, a function with default arguments at each arity. " <>
        "Without that, run mix deps.compile #{package} --force",
      :error
    )
  end

  @doc false
  # A module that is called, and has tags in the baseline, with no `.beam` to read them from.
  @spec no_beams([module(), ...]) :: Message.t()
  def no_beams(modules) do
    problem(
      "the .beam of #{some(Enum.map(modules, &inspect/1))} is missing, so its debt tags cannot be read, " <>
        "and the baseline has tags of #{if match?([_], modules), do: "it", else: "them"} that are still " <>
        "called. Compile it again: mix clean, or mix deps.compile <package> --force for a dependency",
      :error
    )
  end

  @doc false
  @spec problem(String.t(), :warning | :error) :: Message.t()
  def problem(text, severity \\ :warning),
    do: %Message{text: "debt: " <> text, severity: severity}

  @doc false
  # A problem that `mix debt_ceiling` reports itself, as the error of the rule or of the config: the
  # compile it makes does not print it a second time.
  @spec reported_problem(String.t()) :: Message.t()
  def reported_problem(text), do: %{problem(text) | reported?: true}
end
