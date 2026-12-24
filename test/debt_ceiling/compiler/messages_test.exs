defmodule DebtCeiling.Compiler.MessagesTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.Compiler.{Message, Messages}
  alias DebtCeiling.Tags.Tag

  @rule %{name: :debt_calls, tier: :hard}

  defp tag(overrides \\ []) do
    struct!(
      %Tag{
        target: {MyApp.Pricing, :compute, 2},
        reason: "pricing v1",
        instead: "MyApp.Pricing.quote/2",
        until: ~D[2027-06-30],
        file: "/project/lib/pricing.ex",
        line: 12
      },
      overrides
    )
  end

  defp site(tag, overrides \\ []) do
    Map.merge(
      %{
        caller: {MyApp.Orders, :total, 1},
        callee_tag: tag,
        file: "lib/orders.ex",
        line: 8,
        at: nil,
        via_macro: false
      },
      Map.new(overrides)
    )
  end

  defp new(tag, overrides \\ []),
    do:
      Map.merge(
        %{tag: tag, sites: [site(tag)], ceiling: 14, assumed: 0, verdict: {:rises, 15}},
        Map.new(overrides)
      )

  defp text(new, rule \\ @rule), do: Messages.new_call(new, rule, false).text

  describe "new_call/3" do
    test "the full warning, exactly" do
      assert text(new(tag())) == """
             debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
               Use MyApp.Pricing.quote/2. This raises its ceiling 14 -> 15; CI refuses the rise.\
             """
    end

    test "without until: and instead:" do
      assert text(new(tag(until: nil, instead: nil))) == """
             debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1).
               This raises its ceiling 14 -> 15; CI refuses the rise.\
             """
    end

    test "CI refuses the rise only for a hard rule" do
      for tier <- [:reviewed, :advisory, nil] do
        assert text(new(tag(instead: nil)), %{@rule | tier: tier}) =~
                 ~r/\n  This raises its ceiling 14 -> 15\.\z/
      end
    end

    test "an allow_rise that covers the rule's new total says the rise is allowed, up to `to`" do
      allow = %{to: 24, reason: "tenant migration"}

      within = %{@rule | tier: :hard} |> Map.merge(%{allow: allow, total: 24})

      assert text(new(tag(instead: nil)), within) =~
               "This raises its ceiling 14 -> 15; CI allows the rise, as the total stays within the 24 that allow_rise allows."

      refute text(new(tag(instead: nil)), within) =~ "refuses"

      assert text(new(tag(instead: nil), verdict: {:rises_at_least, 15}), within) =~
               "14 -> 15 or more; CI allows the rise up to 24 (allow_rise), if the total stays there."

      # Above it, nothing is allowed.
      above = %{within | total: 25}

      assert text(new(tag(instead: nil)), above) =~
               "14 -> 15; CI refuses the rise: the total would be 25, above the 24 that allow_rise allows."

      refute text(new(tag(instead: nil)), above) =~ "CI allows"

      # Without a total (an older caller) or an allowance, as before.
      assert text(new(tag(instead: nil)), %{@rule | tier: :hard}) =~
               "14 -> 15; CI refuses the rise."
    end

    test "a moved call says that the ceiling holds" do
      assert text(new(tag(), verdict: :holds)) == """
             debt: MyApp.Orders.total/1 now calls MyApp.Pricing.compute/2 (pricing v1, due 2027-06-30).
               Use MyApp.Pricing.quote/2. Its ceiling of 14 holds; run mix debt_ceiling to update .debt_ceiling/debt_calls.txt.\
             """
    end

    test "a rise that is larger if files that changed keep their calls" do
      assert text(new(tag(instead: nil), verdict: {:rises_at_least, 15})) =~
               "\n  This raises its ceiling 14 -> 15 or more; CI refuses the rise."
    end

    test "calls counted from the baseline are named as such" do
      assert text(new(tag(instead: nil), assumed: 1)) =~
               "14 -> 15; CI refuses the rise. 1 of its calls is counted from the baseline, as its " <>
                 "file is not compiled in this environment."

      assert text(new(tag(instead: nil), assumed: 2, verdict: :holds)) =~
               ".txt. 2 of its calls are counted from the baseline, as their files are not compiled in " <>
                 "this environment."
    end

    test "a ceiling it cannot judge yet, or at all" do
      files = ["apps/a/lib/a.ex", "apps/b/lib/b.ex"]

      assert text(new(tag(), verdict: {:undecided, files})) =~
               "\n  Use MyApp.Pricing.quote/2. Whether this raises its ceiling of 14 is not decided until " <>
                 "apps/a/lib/a.ex, apps/b/lib/b.ex compile. If it stays undecided, add the :debt_ceiling " <>
                 "compiler and the tracer to that app."

      assert text(new(tag(instead: nil), verdict: {:undecided, ["lib/a.ex"]})) =~
               "\n  Whether this raises its ceiling of 14 is not decided until lib/a.ex compiles."

      assert text(new(tag(instead: nil), verdict: {:unknown, ["lib/a.ex"]})) =~
               "\n  Whether its ceiling of 14 holds is not known: not every call in lib/a.ex is recorded."
    end

    test "a module tag, a call in a module body, a reason over several lines, no reason" do
      tag = tag(target: MyApp.Legacy, reason: "old\n  adapter\n", until: nil, instead: nil)
      new = new(tag, sites: [site(tag, caller: {MyApp.Orders, :body})])
      assert text(new) =~ "debt: MyApp.Orders (body) now calls MyApp.Legacy (old adapter).\n"

      assert text(new(tag(reason: nil))) =~ "(no reason given, due 2027-06-30)."
    end

    test "a call written in a template says where, in the text" do
      tag = tag()
      new = new(tag, sites: [site(tag, line: 3, at: {"lib/page.eex", 3})])
      assert text(new) =~ "now calls MyApp.Pricing.compute/2 at lib/page.eex:3 ("
      refute text(new(tag)) =~ " at lib/"
    end

    test "has a diagnostic for each call, at the place the code is written" do
      tag = tag()
      sites = [site(tag), site(tag, line: 3, at: {"lib/page.eex", 3})]
      message = Messages.new_call(new(tag, sites: sites), @rule, false)

      assert [first, second] = Message.diagnostics(message, "/project")
      assert %Mix.Task.Compiler.Diagnostic{severity: :warning, position: 8} = first
      assert first.file == "/project/lib/orders.ex"
      assert first.compiler_name == "debt_ceiling"
      assert first.message == message.text
      assert {second.file, second.position} == {"/project/lib/page.eex", 3}

      assert %{severity: :error} = Messages.new_call(new(tag), @rule, true)
    end
  end

  test "printable/1 escapes what a tag's text can hold, line by line" do
    tag = tag(reason: "v1\e[31mred ##[error]x\u202E", instead: "::error::y")
    message = Messages.new_call(new(tag), @rule, false)

    printed = Message.printable(message)
    refute printed =~ "\e"
    refute printed =~ "##["
    refute printed =~ "\u202E"
    assert printed =~ "v1\\x1B[31mred #\\#[error]x\\u{202E}"
    # Each of the message's own lines is kept.
    assert length(String.split(printed, "\n")) == length(String.split(message.text, "\n"))

    assert [diagnostic] = Message.diagnostics(message, "/project")
    assert diagnostic.message == printed

    lines = Message.printable(%Message{text: "debt: a\n::error::b\n  ::c"})
    assert lines == "debt: a\n\\::error::b\n  \\::c"
  end

  test "unset/4: a tag without a ceiling says how to set one" do
    tag = tag(until: nil)

    assert Messages.unset(tag, [site(tag), site(tag)], %{@rule | tier: :hard}, :my_app).text ==
             """
             debt: MyApp.Pricing.compute/2 is tagged as debt (pricing v1) and has no ceiling yet: 2 call sites in my_app.
               Run mix debt_ceiling and commit .debt_ceiling/debt_calls.txt to set it.\
             """

    assert Messages.unset(tag, [site(tag)], %{@rule | tier: nil}, :my_app).text == """
           debt: MyApp.Pricing.compute/2 is tagged as debt (pricing v1) and has no ceiling yet: 1 call site in my_app.
             Add a rule with source: :debt_tags to .debt_ceiling.exs to give it one.\
           """
  end

  test "known/1 counts the known call sites" do
    assert Messages.known(12) == "debt: 12 known call sites of tagged code in files just compiled"
    assert Messages.known(1) == "debt: 1 known call site of tagged code in files just compiled"
  end

  test "tag_problems/2 names the tag, where it is and every problem" do
    message =
      Messages.tag_problems(
        tag(problems: ["unknown key :untill", "reason is required"]),
        "/project"
      )

    assert message.text ==
             "debt: the tag of MyApp.Pricing.compute/2 (lib/pricing.ex:12) has problems: " <>
               "unknown key :untill; reason is required"

    assert [%{file: "/project/lib/pricing.ex", position: 12}] =
             Message.diagnostics(message, "/project")
  end

  test "tag_problems/2 without a known file points at the config" do
    message = Messages.tag_problems(tag(file: nil, line: nil, problems: ["p"]), "/project")
    assert message.text == "debt: the tag of MyApp.Pricing.compute/2 has problems: p"

    assert [%{file: "/project/.debt_ceiling.exs", position: 0}] =
             Message.diagnostics(message, "/project")
  end

  test "a message without a place points at the config" do
    message = Messages.problem("something is wrong", :error)
    assert message.text == "debt: something is wrong"

    assert [%{file: "/project/.debt_ceiling.exs", position: 0, severity: :error}] =
             Message.diagnostics(message, "/project")
  end

  describe "overdue/2" do
    test "the line for one caller, exactly" do
      assert %{severity: :warning, print?: true, places: [{"lib/orders.ex", 8}], text: text} =
               Messages.overdue([site(tag(reason: "pricing\n  v1."))], 12)

      assert text ==
               "debt: MyApp.Orders.total/1 calls MyApp.Pricing.compute/2, overdue since 2027-06-30 " <>
                 "(12 days): pricing v1. Use MyApp.Pricing.quote/2."

      no_instead = fn fields ->
        Messages.overdue([site(tag([instead: nil] ++ fields))], 1).text
      end

      assert no_instead.(reason: nil) =~ "(1 day): no reason given."
      assert no_instead.(reason: "Use x!") =~ ~r/\(1 day\): Use x!\z/
    end

    test "a single call in a template says where, in the text" do
      tag = tag()
      message = Messages.overdue([site(tag, line: 3, at: {"lib/page.eex", 3})], 1)

      assert message.text =~
               "MyApp.Orders.total/1 calls MyApp.Pricing.compute/2 at lib/page.eex:3, overdue"
    end

    test "one line for the calls of a file, with each place" do
      tag = tag()
      again = site(tag, line: 3, at: {"lib/page.eex", 3})

      assert %{places: [{"lib/orders.ex", 8}, {"lib/page.eex", 3}], text: text} =
               Messages.overdue([site(tag), again], 1)

      assert text ==
               "debt: MyApp.Orders.total/1 calls MyApp.Pricing.compute/2 (2 times), overdue since " <>
                 "2027-06-30 (1 day): pricing v1. Use MyApp.Pricing.quote/2."

      other = site(tag, caller: {MyApp.Orders, :tax, 1}, line: 9)
      assert %{places: [_, _, _], text: text} = Messages.overdue([site(tag), again, other], 1)

      assert text ==
               "debt: 3 calls of MyApp.Pricing.compute/2 in lib/orders.ex, overdue since 2027-06-30 " <>
                 "(1 day): pricing v1. Use MyApp.Pricing.quote/2."
    end
  end

  test "more_overdue/1 has no place" do
    message = Messages.more_overdue(12)
    assert message.text == "debt: and 12 more calls of overdue tags: run mix debt_ceiling"
    assert Message.diagnostics(message, "/project") == []
    assert Messages.more_overdue(1).text =~ "and 1 more call of"
  end

  test "failed/2 says why the compile fails" do
    assert Messages.failed(1, false) ==
             "debt: 1 new call of tagged code fails this compile: warnings are errors, and its tag is " <>
               "strict (its own strict: true, or strict: true in .debt_ceiling.exs)"

    assert Messages.failed(1, true) ==
             Messages.failed(1, false) <>
               "\n  If an app compiled later has just lost calls, run mix compile " <>
               "--no-warnings-as-errors once."

    assert Messages.failed(2, false) =~ "debt: 2 new calls of tagged code fail this compile: "
  end

  test "no_package_docs/2" do
    assert %{severity: :error, text: text} = Messages.no_package_docs("old", [Old.Client])

    assert text ==
             "debt: docs are missing for Old.Client in old; debt tags cannot be read, and the baseline " <>
               "has some of old's. With docs: false in its own mix.exs, tag the code in debt_tags: in " <>
               ".debt_ceiling.exs, a function with default arguments at each arity. Without that, run " <>
               "mix deps.compile old --force"
  end

  test "no_docs/2" do
    assert %{severity: :error, text: text} = Messages.no_docs(:my_app, :all)

    assert text ==
             "debt: docs are disabled for my_app; debt tags cannot be read. Turn docs on in its " <>
               "elixirc_options for this environment, or comment out the :debt_tags rule in " <>
               ".debt_ceiling.exs"

    assert Messages.no_docs(:my_app, [MyApp.A, MyApp.B]).text ==
             "debt: docs are missing for MyApp.A, MyApp.B in my_app; debt tags cannot be read. " <>
               "Compile my_app with docs: remove docs: false from its elixirc_options " <>
               "if it is there, then run mix compile --force"
  end

  test "private_tag/3" do
    assert Messages.private_tag("lib/a.ex", 3, "one/1").text ==
             "debt: @doc debt: on the private one/1 (lib/a.ex:3) has no effect: Elixir drops the docs " <>
               "of private functions. Tag a public function or the module."
  end

  test "dropped/1 names the files and the first error" do
    assert Messages.dropped([{"lib/a.ex", ["boom", "bang"]}]).text ==
             "debt: some calls in 1 file are not counted, as DebtCeiling.Tracer failed on them: " <>
               "lib/a.ex (boom). This is a bug in debt_ceiling: please report it at " <>
               "https://github.com/bglusman/debt_ceiling/issues."

    files = for i <- 1..4, do: {"lib/#{i}.ex", ["e#{i}"]}

    assert Messages.dropped(files).text =~
             "in 4 files are not counted, as DebtCeiling.Tracer failed on them: lib/1.ex, lib/2.ex, " <>
               "lib/3.ex and 1 more (e1). This"
  end

  test "dropped/1 does not call a module without debug info a bug" do
    text =
      Messages.dropped([{"lib/a.ex", ["A uses apply/3, and the module has no debug info (x)"]}]).text

    assert text =~ "Compile with debug info"
    refute text =~ "bug in debt_ceiling"
  end

  test "dropped/1 names every module without debug info, so they are mended in one go" do
    no_debug = fn name ->
      "#{name} uses apply/3 or Function.capture/3, and the module has no debug info (x)"
    end

    files = for name <- ~w(A B C), do: {"lib/#{String.downcase(name)}.ex", [no_debug.(name)]}
    text = Messages.dropped(files).text

    for name <- ~w(A B C), do: assert(text =~ no_debug.(name))
    # The advice once, and a bug of the tracer's own in the same files is not hidden.
    assert length(String.split(text, "Compile with debug info")) == 2

    text = Messages.dropped([{"lib/a.ex", [no_debug.("A")]}, {"lib/b.ex", ["boom"]}]).text
    assert text =~ no_debug.("A") and text =~ "boom" and text =~ "bug in debt_ceiling"
  end

  test "other_version/1 has no list of files: it is most often all of them" do
    assert Messages.other_version(3).text ==
             "debt: the calls in 3 files are not counted, as another version of debt_ceiling recorded " <>
               "them. Run mix compile --force once in this environment."
  end

  test "unrecorded/1 names the first files" do
    assert Messages.unrecorded(["lib/a.ex"]).text ==
             "debt: the calls in 1 file are not counted, as it has no current call record: lib/a.ex. " <>
               "Run mix compile --force, and check that DebtCeiling.Tracer is in " <>
               "elixirc_options[:tracers] for this environment."

    files = for i <- 1..5, do: "lib/#{i}.ex"

    assert Messages.unrecorded(files).text =~
             "in 5 files are not counted, as they have no current"

    assert Messages.unrecorded(files).text =~ ": lib/1.ex, lib/2.ex, lib/3.ex and 2 more. Run"
  end
end
