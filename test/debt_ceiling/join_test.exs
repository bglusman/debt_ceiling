defmodule DebtCeiling.JoinTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Baseline, Join}
  alias DebtCeiling.Tags.Tag

  defp record(file, calls), do: %{file: file, calls: calls}

  defp call(caller, callee, line, opts \\ []) do
    Map.merge(
      %{caller: caller, callee: callee, line: line, kind: :remote_function, via_macro: false},
      Map.new(opts)
    )
  end

  defp tags(targets), do: Map.new(targets, &{&1, %Tag{target: &1, reason: "r"}})

  defp found(records, tags, opts \\ []) do
    for site <- Join.call_sites(records, tags, opts),
        do: {site.file, site.line, site.caller, site.callee_tag.target}
  end

  describe "call_sites/3" do
    test "a function's tag matches calls of that function and arity only" do
      records = [
        record("lib/a.ex", [
          call({A, :run, 0}, {Old, :go, 1}, 3),
          call({A, :run, 0}, {Old, :go, 2}, 4),
          call({A, :run, 0}, {Old, :stop, 1}, 5),
          call({A, :run, 0}, {Other, :go, 1}, 6)
        ])
      ]

      assert found(records, tags([{Old, :go, 1}])) == [
               {"lib/a.ex", 3, {A, :run, 0}, {Old, :go, 1}}
             ]
    end

    test "a module's tag matches every call into it, its struct and its import" do
      records = [
        record("lib/a.ex", [
          call({A, :body}, {Old, :__using__, 1}, 1, kind: :remote_macro),
          call({A, :body}, {Old, :import}, 2, kind: :import),
          call({A, :run, 0}, {Old, :go, 1}, 3),
          call({A, :run, 0}, {Old, :struct}, 4, kind: :struct_expansion),
          call({A, :run, 0}, {Old.Nested, :go, 1}, 5)
        ])
      ]

      assert for({_file, line, _caller, Old} <- found(records, tags([Old])), do: line) ==
               [1, 2, 3, 4]
    end

    test "a function's tag does not match a struct or an import of its module" do
      records = [
        record("lib/a.ex", [
          call({A, :run, 0}, {Old, :struct}, 1),
          call({A, :body}, {Old, :import}, 2)
        ])
      ]

      assert found(records, tags([{Old, :struct, 0}, {Old, :import, 1}])) == []
    end

    test "a call of a tagged function in a tagged module is a call site of both tags" do
      records = [record("lib/a.ex", [call({A, :run, 0}, {Old, :go, 1}, 3)])]

      assert Enum.sort(found(records, tags([Old, {Old, :go, 1}]))) ==
               Enum.sort([
                 {"lib/a.ex", 3, {A, :run, 0}, Old},
                 {"lib/a.ex", 3, {A, :run, 0}, {Old, :go, 1}}
               ])
    end

    test "calls from the tagged module itself are left out, those from a nested module are not" do
      records = [
        record("lib/old.ex", [
          call({Old, :other, 0}, {Old, :go, 1}, 3),
          call({Old, :body}, {Old, :go, 1}, 4),
          call({Old.Nested, :run, 0}, {Old, :go, 1}, 5)
        ])
      ]

      for target <- [Old, {Old, :go, 1}] do
        assert found(records, tags([target])) == [
                 {"lib/old.ex", 5, {Old.Nested, :run, 0}, target}
               ]
      end
    end

    test "count_macro_generated: false drops calls a macro generated" do
      records = [
        record("lib/a.ex", [
          call({A, :run, 0}, {Old, :go, 1}, 3, via_macro: true),
          call({A, :run, 0}, {Old, :go, 1}, 4)
        ])
      ]

      tags = tags([{Old, :go, 1}])
      assert length(found(records, tags)) == 2
      assert length(found(records, tags, count_macro_generated: true)) == 2
      assert [{_, 4, _, _}] = found(records, tags, count_macro_generated: false)
    end

    test "sites are sorted by file and line and keep where the code is written" do
      at = {"lib/page.eex", 9}

      records = [
        record("lib/b.ex", [call({B, :run, 0}, {Old, :go, 1}, 9, at: at)]),
        record("lib/a.ex", [
          call({A, :run, 0}, {Old, :go, 1}, 7),
          call({A, :run, 0}, {Old, :go, 1}, 2)
        ])
      ]

      sites = Join.call_sites(records, tags([{Old, :go, 1}]))

      assert Enum.map(sites, &{&1.file, &1.line}) == [
               {"lib/a.ex", 2},
               {"lib/a.ex", 7},
               {"lib/b.ex", 9}
             ]

      assert Enum.map(sites, & &1.at) == [nil, nil, at]
    end

    test "no records or no tags give no sites" do
      assert Join.call_sites([], tags([Old])) == []
      assert found([record("lib/a.ex", [call({A, :run, 0}, {Old, :go, 1}, 3)])], %{}) == []
    end
  end

  test "tags/2: the config's tag wins over the docs' for the same target" do
    doc = %{tags([Old, {Old, :go, 1}]) | Old => %Tag{target: Old, reason: "docs"}}
    config = %Tag{target: Old, reason: "config", source: :config}

    assert %{Old => ^config, {Old, :go, 1} => %Tag{reason: "r"}} = Join.tags(doc, [config])
  end

  describe "keys" do
    test "a call site's key is its file, caller and callee, for functions and module bodies" do
      records = [
        record("lib/a.ex", [
          call({A.B, :run?, 2}, {Old, :go, 1}, 3),
          call({A.B, :body}, {Old, :go, 1}, 4, at: {"lib/page.eex", 1})
        ])
      ]

      assert Enum.map(Join.call_sites(records, tags([{Old, :go, 1}])), &Join.site_key/1) == [
               ["lib/a.ex", "A.B.run?/2", "Old.go/1"],
               ["lib/a.ex", "A.B (body)", "Old.go/1"]
             ]

      assert [["lib/a.ex", "A.B.run?/2", "Old"], _] =
               Enum.map(Join.call_sites(records, tags([Old])), &Join.site_key/1)
    end

    test "names that need quotes hold no tab or line break, so a baseline can carry them" do
      assert Join.callee_name({:old_erl, :"odd\tname\n", 0}) == ~S(:old_erl."odd\tname\n"/0)
      assert Join.caller_name({A, :+, 2}) == "A.+/2"
    end

    test "a tag's key is its file relative to the root, (tag) and the callee" do
      doc = %Tag{target: {Old, :go, 1}, file: "/work/app/lib/old.ex", source: :doc}
      config = %Tag{target: Old, file: ".debt_ceiling.exs", source: :config}

      assert Join.tag_key(doc, "/work/app") == ["lib/old.ex", "(tag)", "Old.go/1"]
      assert Join.tag_key(config, "/work/app") == [".debt_ceiling.exs", "(tag)", "Old"]

      # A path outside the root, or none, would differ between machines.
      for file <- ["/home/me/.deps/old.ex", nil] do
        assert Join.tag_key(%{doc | file: file}, "/work/app") ==
                 ["(outside the project)", "(tag)", "Old.go/1"]
      end
    end

    test "tag_key?/1 and the group column agree with the keys" do
      key = Join.tag_key(%Tag{target: Old, file: ".debt_ceiling.exs", source: :config}, "/")
      assert Join.tag_key?(key)
      refute Join.tag_key?(["lib/a.ex", "A.run/0", "Old"])
      assert Enum.at(key, Join.group_column()) == "Old"
    end
  end

  test "ceilings/1 sums each callee's rows; a row of another shape belongs to none" do
    rows = %{
      ["lib/old.ex", "(tag)", "Old"] => 1,
      ["lib/a.ex", "A.run/0", "Old"] => 2,
      ["lib/a.ex", "A.run/0", "New"] => 4,
      ["lib/a.ex"] => 8
    }

    assert Join.ceilings(%Baseline{rule: :debt_calls, rows: rows}) == %{"Old" => 3, "New" => 4}
  end
end
