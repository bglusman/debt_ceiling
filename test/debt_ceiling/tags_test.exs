defmodule DebtCeiling.TagsTest do
  # Not async: the fixture is compiled with a global compiler option and loaded under fixed names.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias DebtCeiling.Fixtures.Tagged.{Funs, HiddenFirst, HiddenLast, Legacy, Plain}
  alias DebtCeiling.Tags
  alias DebtCeiling.Tags.Tag

  setup {DebtCeiling.Test.TmpDir, :unique}

  @fixture Path.expand("../fixtures/tagged_app/lib", __DIR__)
  @instead_problem "instead must be a string (a module in @doc metadata creates a compile-time " <>
                     "dependency)"

  # Compiles fixture files into `dir/<out>` and returns `%{module => beam path}`; the modules are
  # unloaded and the directory leaves the code path when the test exits.
  defp compile!(dir, opts \\ []) do
    files =
      opts
      |> Keyword.get(:files, ["*.ex"])
      |> Enum.flat_map(&Path.wildcard(Path.expand(&1, @fixture)))

    out = Path.join(dir, Keyword.get(opts, :out, "ebin"))
    File.mkdir_p!(out)
    previous = Code.get_compiler_option(:docs)
    Code.put_compiler_option(:docs, Keyword.get(opts, :docs, true))

    try do
      {:ok, modules, _warnings} =
        Kernel.ParallelCompiler.compile_to_path(files, out, return_diagnostics: true)

      Code.prepend_path(out)

      on_exit(fn ->
        Enum.each(modules, &unload/1)
        Code.delete_path(out)
      end)

      Map.new(modules, &{&1, Path.join(out, "#{&1}.beam")})
    after
      Code.put_compiler_option(:docs, previous)
    end
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
  end

  defp line_of(file, text) do
    @fixture
    |> Path.join(file)
    |> File.read!()
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, text))
    |> Kernel.+(1)
  end

  defp by_target(tags), do: Map.new(tags, &{&1.target, &1})

  # Gives every beam an mtime in the past: a beam written in the current second is never cached.
  defp age!(beams) do
    for {_module, beam} <- beams, do: File.touch!(beam, System.os_time(:second) - 10)
  end

  # Replaces a beam with garbage of the same size and mtime, so reading it again would fail.
  defp spoil!(beam) do
    %File.Stat{size: size, mtime: mtime} = File.stat!(beam, time: :posix)
    File.write!(beam, :binary.copy("x", size))
    File.touch!(beam, mtime)
  end

  describe "parse/1" do
    test "normalizes a full tag" do
      assert Tags.parse(
               reason: "pricing v1",
               instead: "MyApp.Pricing.quote/2",
               until: ~D[2027-06-30],
               strict: true,
               on_due: :fail
             ) ==
               {[
                  reason: "pricing v1",
                  instead: "MyApp.Pricing.quote/2",
                  until: ~D[2027-06-30],
                  strict: true,
                  on_due: :fail
                ], []}
    end

    test "fills defaults: no instead, until or on_due, not strict" do
      assert Tags.parse(reason: "r") ==
               {[reason: "r", instead: nil, until: nil, strict: nil, on_due: nil], []}
    end

    test "key order does not matter" do
      assert Tags.parse(on_due: :fail, reason: "r") == Tags.parse(reason: "r", on_due: :fail)
    end

    test "reports each key's problem by name and drops the bad value" do
      for {meta, problems, kept} <- [
            {[], ["reason is required"], [reason: nil]},
            {[reason: :r], ["reason must be a string"], [reason: nil]},
            {[reason: "  "], ["reason must not be blank"], [reason: nil]},
            {[reason: "r", instead: Some.Module], [@instead_problem], [instead: nil]},
            {[reason: "r", instead: {Some, :f, 1}], [@instead_problem], [instead: nil]},
            {[reason: "r", instead: ""], ["instead must not be blank"], [instead: nil]},
            {[reason: "r", until: "2027-01-01"], ["until must be a Date"], [until: nil]},
            {[reason: "r", until: ~N[2027-01-01 00:00:00]], ["until must be a Date"],
             [until: nil]},
            {[reason: "r", until: %{~D[2027-01-01] | month: 13}], ["until must be a Date"],
             [until: nil]},
            {[reason: "r", until: %{~D[2027-01-01] | calendar: Some.Calendar}],
             ["until must be a Date"], [until: nil]},
            {[reason: "r", strict: "yes"], ["strict must be a boolean"], [strict: nil]},
            {[reason: "r", on_due: :error], ["on_due must be :warn or :fail"], [on_due: nil]},
            {[reason: "r", on_due: :warn], ["on_due needs an until"], [on_due: :warn]},
            {[reason: "r", untill: ~D[2027-01-01]],
             [
               "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline"
             ], [until: nil]},
            {[untill: 1, reson: "r"],
             [
               "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline",
               "unknown key :reson (known: reason, instead, until, strict, on_due); it may hide a deadline",
               "reason is required"
             ], [reason: nil]},
            {[reason: "a", reason: "b"], ["duplicate key :reason"], [reason: "a"]}
          ] do
        {normalized, got} = Tags.parse(meta)
        assert got == problems, "#{inspect(meta)}: #{inspect(got)}"

        for {key, value} <- kept,
            do: assert(normalized[key] == value, "#{inspect(meta)}: #{inspect(normalized)}")

        assert Keyword.keys(normalized) == [:reason, :instead, :until, :strict, :on_due]
      end
    end

    test "a value that is not a keyword list is one problem" do
      for meta <- ["text", :debt, true, nil, %{reason: "r"}, [1, 2], [{:reason, "r"} | :tail]] do
        assert {[reason: nil, instead: nil, until: nil, strict: nil, on_due: nil],
                ["debt tag must be a keyword list"]} = Tags.parse(meta)
      end
    end

    property "never raises, whatever the term" do
      check all(term <- term()) do
        assert {normalized, problems} = Tags.parse(term)
        assert Keyword.keyword?(normalized)
        assert Enum.all?(problems, &is_binary/1)
      end
    end

    property "never raises on a keyword list of the tag's keys with any values" do
      keys = member_of([:reason, :instead, :until, :strict, :on_due, :other])

      check all(meta <- list_of(tuple({keys, term()}))) do
        assert {normalized, problems} = Tags.parse(meta)
        assert Keyword.keys(normalized) == [:reason, :instead, :until, :strict, :on_due]
        assert Enum.all?(problems, &is_binary/1)
      end
    end
  end

  describe "from_docs/1" do
    test "reads a function tag with every key, its file and the def line", %{tmp_dir: dir} do
      compile!(dir)
      assert {:ok, tags} = Tags.from_docs(Funs)

      assert by_target(tags)[{Funs, :compute, 2}] == %Tag{
               target: {Funs, :compute, 2},
               arities: 2..2,
               reason: "pricing v1",
               instead: "MyApp.Pricing.quote/2",
               until: ~D[2027-06-30],
               strict: true,
               on_due: :fail,
               source: :doc,
               file: Path.join(@fixture, "funs.ex"),
               line: line_of("funs.ex", "def compute("),
               problems: []
             }
    end

    test "a function with default arguments has one tag, with every arity it accepts",
         %{tmp_dir: dir} do
      compile!(dir)
      {:ok, tags} = Tags.from_docs(Funs)

      assert [%Tag{target: {Funs, :defaults, 3}, arities: 1..3, reason: "defaults", line: line}] =
               Enum.filter(tags, &match?({Funs, :defaults, _}, &1.target))

      assert line == line_of("funs.ex", "def defaults(")
    end

    test "@doc false keeps the tag, given before or after it", %{tmp_dir: dir} do
      compile!(dir)
      {:ok, tags} = Tags.from_docs(Funs)
      tags = by_target(tags)

      assert %Tag{reason: "hidden first", line: first} = tags[{Funs, :hidden_first, 0}]

      # Elixir 1.17 records only the line of the first `@doc`, not that of the `def`.
      expected =
        if Version.match?(System.version(), ">= 1.18.0"),
          do: "def hidden_first",
          else: "@doc false"

      assert first == line_of("funs.ex", expected)
      assert %Tag{reason: "hidden last"} = tags[{Funs, :hidden_last, 0}]
    end

    test "a macro is tagged like a function", %{tmp_dir: dir} do
      compile!(dir)
      {:ok, tags} = Tags.from_docs(Funs)
      assert %Tag{reason: "macro debt", source: :doc} = by_target(tags)[{Funs, :legacy_macro, 1}]
    end

    test "untagged functions have no tag", %{tmp_dir: dir} do
      compile!(dir)
      {:ok, tags} = Tags.from_docs(Funs)

      assert tags |> Enum.map(& &1.target) |> Enum.sort() ==
               Enum.sort([
                 {Funs, :compute, 2},
                 {Funs, :defaults, 3},
                 {Funs, :hidden_first, 0},
                 {Funs, :hidden_last, 0},
                 {Funs, :legacy_macro, 1},
                 {Funs, :typo, 0},
                 {Funs, :module_instead, 0},
                 {Funs, :not_keyword, 0}
               ])
    end

    test "a tag with problems is kept and carries them", %{tmp_dir: dir} do
      compile!(dir)
      {:ok, tags} = Tags.from_docs(Funs)
      tags = by_target(tags)

      assert %Tag{
               reason: nil,
               until: nil,
               problems: [
                 "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline",
                 "reason is required"
               ]
             } =
               tags[{Funs, :typo, 0}]

      assert %Tag{reason: "module instead", instead: nil, problems: [@instead_problem]} =
               tags[{Funs, :module_instead, 0}]

      assert %Tag{problems: ["debt tag must be a keyword list"]} = tags[{Funs, :not_keyword, 0}]
    end

    test "@moduledoc debt: tags the module", %{tmp_dir: dir} do
      compile!(dir)

      assert Tags.from_docs(Legacy) ==
               {:ok,
                [
                  %Tag{
                    target: Legacy,
                    reason: "legacy adapter",
                    instead: "Req",
                    source: :moduledoc,
                    file: Path.join(@fixture, "legacy.ex"),
                    line: 1
                  }
                ]}
    end

    test "@moduledoc false keeps the module tag, given before or after it", %{tmp_dir: dir} do
      compile!(dir)

      assert {:ok, [%Tag{target: HiddenFirst, reason: "hidden module, false first"}]} =
               Tags.from_docs(HiddenFirst)

      assert {:ok, [%Tag{target: HiddenLast, reason: "hidden module, false last"}]} =
               Tags.from_docs(HiddenLast)
    end

    test "a module without tags has none", %{tmp_dir: dir} do
      compile!(dir)
      assert Tags.from_docs(Plain) == {:ok, []}
    end

    test "a module compiled without docs is :no_docs", %{tmp_dir: dir} do
      compile!(dir, files: ["plain.ex"], docs: false)
      assert Tags.from_docs(Plain) == {:error, :no_docs}
    end

    test "a module that cannot be found is an error naming it" do
      assert {:error, message} = Tags.from_docs(DebtCeiling.Fixtures.Tagged.Missing)
      assert message =~ "DebtCeiling.Fixtures.Tagged.Missing"
    end

    test "a value that is not a module is an error" do
      assert {:error, message} = Tags.from_docs("Elixir.Foo")
      assert message =~ ~s("Elixir.Foo")
    end
  end

  test "source?/1 is whether the file a beam was compiled from is known and there", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "gone.ex")
    File.write!(file, "defmodule DebtCeiling.Fixtures.Gone do\nend\n")

    {:ok, [module], _} =
      Kernel.ParallelCompiler.compile_to_path([file], dir, return_diagnostics: true)

    on_exit(fn -> unload(module) end)
    beam = Path.join(dir, "#{module}.beam")

    assert Tags.source?(beam)
    File.rm!(file)
    refute Tags.source?(beam)
    refute Tags.source?(Path.join(dir, "none.beam"))
  end

  describe "deadline_problems" do
    # As the compiler reads them, from docs.
    defp deadline_problems(dir, meta) do
      n = System.unique_integer([:positive])
      file = Path.join(dir, "due#{n}.ex")

      File.write!(file, """
      defmodule DebtCeiling.Fixtures.Due#{n} do
        @doc debt: #{inspect(meta)}
        def f, do: :ok
      end
      """)

      [{module, beam}] = Map.to_list(compile!(dir, files: [file]))
      {:ok, %{tags: tags}} = Tags.index([{module, beam}], Path.join(dir, "cache#{n}"))
      [%Tag{} = tag] = Map.values(tags)
      assert tag.deadline_problems -- tag.problems == []
      tag.deadline_problems
    end

    test "are the problems that leave the date, or what it does, unknown", %{tmp_dir: dir} do
      date = ~D[2027-06-30]

      for {meta, expected} <- [
            {[reason: "r", until: date, on_due: :fail], []},
            {[reason: "r"], []},
            {[until: date, instead: 1, strict: 1], []},
            {[reason: "r", until: "2027-06-30"], ["until must be a Date"]},
            {[reason: "r", until: date, until: date], ["duplicate key :until"]},
            {[reason: "r", until: date, on_due: :error], ["on_due must be :warn or :fail"]},
            {[reason: "r", until: date, on_due: :fail, on_due: :warn], ["duplicate key :on_due"]},
            # A misspelt key may be a deadline.
            {[reason: "r", untill: "2027-06-30"],
             [
               "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline"
             ]},
            {[reason: "r", until: date, ondue: :fail],
             [
               "unknown key :ondue (known: reason, instead, until, strict, on_due); it may hide a deadline"
             ]},
            {[reason: "r", on_due: :fail], ["on_due needs an until"]},
            {[reason: "r", untill: date, on_due: :fail],
             [
               "unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline",
               "on_due needs an until"
             ]},
            {"by 2027-06-30", ["debt tag must be a keyword list"]}
          ] do
        assert deadline_problems(dir, meta) == expected, inspect(meta)
      end
    end
  end

  describe "from_config/1" do
    test "builds config tags for modules and functions" do
      assert Tags.from_config([
               {Legacy, reason: "use Req", instead: "Req"},
               {{Jason, :decode!, 1},
                reason: "use MyApp.JSON.decode!/1", until: ~D[2027-06-30], on_due: :fail}
             ]) ==
               {:ok,
                [
                  %Tag{
                    target: Legacy,
                    reason: "use Req",
                    instead: "Req",
                    source: :config,
                    file: ".debt_ceiling.exs"
                  },
                  %Tag{
                    target: {Jason, :decode!, 1},
                    arities: 1..1,
                    reason: "use MyApp.JSON.decode!/1",
                    until: ~D[2027-06-30],
                    on_due: :fail,
                    source: :config,
                    file: ".debt_ceiling.exs"
                  }
                ]}
    end

    test "a config tag that does not say on_due: leaves it to deadlines:" do
      assert {:ok, [%Tag{on_due: nil}, %Tag{on_due: :warn}]} =
               Tags.from_config([
                 {Legacy, reason: "r"},
                 {Jason, reason: "r", until: ~D[2027-06-30], on_due: :warn}
               ])
    end

    test "on_due: without until: is an error" do
      assert Tags.from_config([{Legacy, reason: "r", on_due: :fail}]) ==
               {:error, "debt_tags[0] (#{inspect(Legacy)}): on_due needs an until"}
    end

    test "no entries is no tags" do
      assert Tags.from_config([]) == {:ok, []}
    end

    test "a tag's problems are an error naming the entry" do
      assert Tags.from_config([
               {Legacy, reason: "ok"},
               {{Jason, :decode!, 1}, untill: ~D[2027-01-01]}
             ]) ==
               {:error,
                "debt_tags[1] (Jason.decode!/1): unknown key :untill (known: reason, instead, until, strict, on_due); it may hide a deadline; reason is required"}

      assert Tags.from_config([{Legacy, reason: "r", instead: Req}]) ==
               {:error, "debt_tags[0] (DebtCeiling.Fixtures.Tagged.Legacy): #{@instead_problem}"}

      assert Tags.from_config([{Legacy, "use Req"}]) ==
               {:error,
                "debt_tags[0] (DebtCeiling.Fixtures.Tagged.Legacy): debt tag must be a keyword list"}
    end

    test "a tag on a module whose calls are not recorded is an error, not a count of zero" do
      for {target, name, module} <- [
            {Kernel, "Kernel", "Kernel"},
            {{Kernel, :apply, 3}, "Kernel.apply/3", "Kernel"},
            {Kernel.SpecialForms, "Kernel.SpecialForms", "Kernel.SpecialForms"},
            {{Module, :create, 3}, "Module.create/3", "Module"},
            {:elixir_eval, ":elixir_eval", ":elixir_eval"}
          ] do
        assert Tags.from_config([{Legacy, reason: "ok"}, {target, reason: "r"}]) ==
                 {:error,
                  "debt_tags[1] (#{name}): calls to #{module} are not recorded, so " <>
                    "this tag would never count one"}
      end
    end

    test "a malformed entry or target is an error naming the entry" do
      shape = "expected {Module, opts} or {{Module, :fun, arity}, opts}"

      for {entries, message} <- [
            {[Legacy], "debt_tags[0]: #{shape}, got: DebtCeiling.Fixtures.Tagged.Legacy"},
            {[{Legacy, [reason: "r"], :extra}],
             "debt_tags[0]: #{shape}, got: " <>
               ~s({DebtCeiling.Fixtures.Tagged.Legacy, [reason: "r"], :extra})},
            {[{"Legacy", reason: "r"}], ~s(debt_tags[0]: #{shape}, got: "Legacy")},
            {[{nil, reason: "r"}], "debt_tags[0]: #{shape}, got: nil"},
            {[{true, reason: "r"}], "debt_tags[0]: #{shape}, got: true"},
            {[{{Jason, :decode!}, reason: "r"}],
             "debt_tags[0]: #{shape}, got: {Jason, :decode!}"},
            {[{{Jason, :decode!, -1}, reason: "r"}],
             "debt_tags[0]: #{shape}, got: {Jason, :decode!, -1}"},
            {[{{Jason, :decode!, 256}, reason: "r"}],
             "debt_tags[0]: #{shape}, got: {Jason, :decode!, 256}"},
            {[{{Jason, "decode!", 1}, reason: "r"}],
             ~s(debt_tags[0]: #{shape}, got: {Jason, "decode!", 1})},
            {[{{nil, :decode!, 1}, reason: "r"}],
             "debt_tags[0]: #{shape}, got: {nil, :decode!, 1}"}
          ] do
        assert Tags.from_config(entries) == {:error, message}
      end
    end

    test "a target tagged twice is an error naming both entries" do
      assert Tags.from_config([
               {{Jason, :decode!, 1}, reason: "a"},
               {Legacy, reason: "b"},
               {{Jason, :decode!, 1}, reason: "c"}
             ]) == {:error, "debt_tags[2] (Jason.decode!/1): already tagged by debt_tags[0]"}
    end

    test "entries that are not a list are an error" do
      message = "debt_tags must be a list of {Module, opts} or {{Module, :fun, arity}, opts}"

      for entries <- [%{}, :tags, [{Legacy, reason: "r"} | :tail]] do
        assert Tags.from_config(entries) == {:error, message}
      end
    end
  end

  describe "index/2" do
    test "maps every tagged target of the modules to its tag", %{tmp_dir: dir} do
      beams = compile!(dir)
      cache = Path.join(dir, "cache/tags.etf")

      assert {:ok, %{tags: index, no_docs: []} = whole} = Tags.index(Enum.to_list(beams), cache)

      assert %Tag{reason: "pricing v1"} = index[{Funs, :compute, 2}]
      assert %Tag{reason: "defaults"} = index[{Funs, :defaults, 3}]
      assert %Tag{reason: "legacy adapter", source: :moduledoc} = index[Legacy]
      assert %Tag{reason: "hidden module, false last"} = index[HiddenLast]
      refute Map.has_key?(index, Plain)
      assert map_size(index) == 11

      # Tagged or not, a function with default arguments is found at any arity it accepts.
      assert whole.optional ==
               Map.new(1..3, &{{Funs, :defaults, &1}, 1..3})
               |> Map.merge(Map.new(0..1, &{{Plain, :optional, &1}, 0..1}))

      assert File.regular?(cache)
    end

    test "a second call reads no beam whose size and mtime are unchanged", %{tmp_dir: dir} do
      beams = compile!(dir)
      age!(beams)
      cache = Path.join(dir, "tags.etf")
      {:ok, first} = Tags.index(Enum.to_list(beams), cache)

      spoil!(beams[Funs])
      assert Tags.index(Enum.to_list(beams), cache) == {:ok, first}
    end

    test "a beam with a new mtime is read again, the others come from the cache",
         %{tmp_dir: dir} do
      beams = compile!(dir)
      age!(beams)
      cache = Path.join(dir, "tags.etf")
      {:ok, first} = Tags.index(Enum.to_list(beams), cache)

      # Legacy is spoiled but unchanged in size and mtime, so it must come from the cache.
      spoil!(beams[Legacy])
      File.touch!(beams[Funs], System.os_time(:second) - 5)
      assert Tags.index(Enum.to_list(beams), cache) == {:ok, first}

      spoil!(beams[Funs])
      File.touch!(beams[Funs], System.os_time(:second) - 3)
      assert {:error, message} = Tags.index(Enum.to_list(beams), cache)
      assert message =~ beams[Funs]
    end

    test "a beam written in the cache's own second is not trusted next time", %{tmp_dir: dir} do
      beams = compile!(dir)
      File.touch!(beams[Funs], System.os_time(:second) + 60)
      age!(Map.delete(beams, Funs))
      cache = Path.join(dir, "tags.etf")
      {:ok, _index} = Tags.index(Enum.to_list(beams), cache)

      spoil!(beams[Funs])
      assert {:error, message} = Tags.index(Enum.to_list(beams), cache)
      assert message =~ beams[Funs]
    end

    test "a fully cached call does not rewrite the cache", %{tmp_dir: dir} do
      beams = compile!(dir)
      age!(beams)
      cache = Path.join(dir, "tags.etf")
      {:ok, first} = Tags.index(Enum.to_list(beams), cache)

      old = System.os_time(:second) - 100
      File.touch!(cache, old)
      content = File.read!(cache)

      assert Tags.index(Enum.to_list(beams), cache) == {:ok, first}
      assert File.stat!(cache, time: :posix).mtime == old
      assert File.read!(cache) == content

      # A call that drops a module changes what is kept, so it writes.
      {:ok, _index} = Tags.index([{Legacy, beams[Legacy]}], cache)
      assert File.stat!(cache, time: :posix).mtime != old
    end

    test "a target declared twice keeps the first tag, which names the other", %{tmp_dir: dir} do
      beams = compile!(dir)
      cache = Path.join(dir, "tags.etf")
      also = "also declared at #{Path.join(@fixture, "legacy.ex")}:1"

      assert {:ok, %{tags: index}} =
               Tags.index([{Legacy, beams[Legacy]}, {Legacy, beams[Legacy]}], cache)

      assert %Tag{reason: "legacy adapter", problems: [^also]} =
               index[Legacy]

      assert {:ok, %{tags: index}} = Tags.index([{Funs, beams[Funs]}, {Funs, beams[Funs]}], cache)

      assert %Tag{problems: ["also declared at " <> _]} = index[{Funs, :compute, 2}]
      assert %Tag{problems: problems} = index[{Funs, :typo, 0}]
      assert List.last(problems) =~ "also declared at "
    end

    test "a module without docs is listed, and cached too", %{tmp_dir: dir} do
      beams = compile!(dir, files: ["plain.ex"], docs: false)
      age!(beams)
      cache = Path.join(dir, "tags.etf")

      assert Tags.index(Enum.to_list(beams), cache) ==
               {:ok, %{tags: %{}, optional: %{}, no_docs: [Plain]}}

      spoil!(beams[Plain])

      assert Tags.index(Enum.to_list(beams), cache) ==
               {:ok, %{tags: %{}, optional: %{}, no_docs: [Plain]}}

      assert Tags.index([{Plain, beams[Plain]}, {Plain, beams[Plain]}], cache) ==
               {:ok, %{tags: %{}, optional: %{}, no_docs: [Plain]}}
    end

    test "a corrupt or foreign cache file is ignored and rewritten", %{tmp_dir: dir} do
      beams = compile!(dir)
      age!(beams)
      cache = Path.join(dir, "tags.etf")
      {:ok, expected} = Tags.index(Enum.to_list(beams), cache)
      version = Mix.Project.config()[:version]

      for content <- [
            "not etf",
            :erlang.term_to_binary(:other),
            :erlang.term_to_binary({:debt_ceiling_tags, 999, version, %{}}),
            :erlang.term_to_binary({:debt_ceiling_tags, 4, "0.0.0-other", %{}}),
            :erlang.term_to_binary({:debt_ceiling_tags, 4, version, %{{"x", 1, 2} => :bad}}),
            :erlang.term_to_binary(
              {:debt_ceiling_tags, 4, version, %{{"x", 1, 2} => {[:bad], %{}}}}
            ),
            :erlang.term_to_binary(
              {:debt_ceiling_tags, 4, version, %{{"x", 1, 2} => {[], :bad}}}
            ),
            :erlang.term_to_binary({:debt_ceiling_tags, 4, version, [:not_a_map]})
          ] do
        File.write!(cache, content)
        assert Tags.index(Enum.to_list(beams), cache) == {:ok, expected}
        assert File.read!(cache) != content
      end
    end

    test "a corrupt cache is rewritten even when nothing can be cached yet", %{tmp_dir: dir} do
      beams = compile!(dir)
      cache = Path.join(dir, "tags.etf")
      File.write!(cache, "not etf")

      {:ok, _index} = Tags.index(Enum.to_list(beams), cache)
      assert File.read!(cache) != "not etf"
    end

    test "only the given modules' entries are kept in the cache", %{tmp_dir: dir} do
      beams = compile!(dir)
      age!(beams)
      cache = Path.join(dir, "tags.etf")
      {:ok, _index} = Tags.index(Enum.to_list(beams), cache)
      {:ok, %{tags: index}} = Tags.index([{Legacy, beams[Legacy]}], cache)
      assert Map.keys(index) == [Legacy]

      spoil!(beams[Funs])
      assert {:error, _} = Tags.index(Enum.to_list(beams), cache)
    end

    test "a cache that cannot be written is not an error", %{tmp_dir: dir} do
      beams = compile!(dir)
      blocker = Path.join(dir, "blocker")
      File.write!(blocker, "a file, not a directory")

      assert {:ok, %{tags: tags}} =
               Tags.index([{Plain, beams[Plain]}], Path.join(blocker, "tags.etf"))

      assert tags == %{}
    end

    test "a missing or unreadable beam is an error naming it", %{tmp_dir: dir} do
      missing = Path.join(dir, "Elixir.Nope.beam")
      assert {:error, message} = Tags.index([{Nope, missing}], Path.join(dir, "tags.etf"))
      assert message =~ missing

      File.write!(missing, "garbage")
      assert {:error, message} = Tags.index([{Nope, missing}], Path.join(dir, "tags.etf"))
      assert message =~ missing
    end

    test "modules that are not {module, beam path} pairs are an error", %{tmp_dir: dir} do
      for modules <- [:x, [Plain], [{"Plain", "p.beam"}], [{Plain, :path}], [{Plain, "p"} | :t]] do
        assert {:error, message} = Tags.index(modules, Path.join(dir, "tags.etf"))
        assert message =~ "{module, beam path}"
      end
    end
  end
end
