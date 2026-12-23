defmodule Mix.Tasks.Compile.DebtCeilingUmbrellaUndeclaredTest do
  # Tagged code in an app or a dependency that the calling app, or another one, does not declare.
  use DebtCeiling.Test.UmbrellaCase, async: true

  describe "a strict tag of an app that is not declared, compiled later" do
    @old """
    defmodule Old do
      @doc debt: [strict: true, reason: "old"]
      def go, do: :ok
    end
    """

    @old_untagged String.replace(@old, ~r/  @doc.*\n/, "")
    @old_new "debt: Attic.run/0 now calls Old.go/0 (old).\n  "

    setup %{tmp_dir: dir} do
      umbrella(dir, %{
        "apps/attic/mix.exs" => mix_exs(:attic, @shared),
        "apps/attic/lib/attic.ex" => @attic,
        "apps/vault/mix.exs" => mix_exs(:vault, @last),
        "apps/vault/lib/old.ex" => @old
      })

      baseline(dir, [
        {@tag_row, 1},
        {@front_row, 1},
        {["apps/vault/lib/old.ex", "(tag)", "Old.go/0"], 1}
      ])

      assert {0, _, _} = compile(dir)
      raised = @old_new <> "This raises its ceiling 1 -> 2 (the tag counts as one)."
      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
      %{raised: raised}
    end

    test "is undecided while its file changed, and gone with the tag", %{tmp_dir: dir} do
      write(dir, %{"apps/vault/lib/old.ex" => @old_untagged})

      undecided =
        @old_new <>
          "Whether this raises its ceiling of 1 is not decided until apps/vault/lib/old.ex compiles." <>
          @remedy

      assert {0, [^undecided], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "still fails when its file changed and kept the tag", %{tmp_dir: dir, raised: raised} do
      write(dir, %{"apps/vault/lib/old.ex" => "# Changed.\n" <> @old})

      assert {1, [@old_new <> "Whether" <> _, ^raised, _failed], _} =
               compile(dir, ["--warnings-as-errors"])

      assert {1, [^raised, _failed], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is undecided when its file is gone", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))
      write(dir, %{"apps/vault/lib/new.ex" => "defmodule New do\nend\n"})

      undecided =
        @old_new <>
          "Whether this raises its ceiling of 1 is not decided until vault compiles." <> @remedy

      assert {0, [^undecided], _} = compile(dir, ["--warnings-as-errors"])
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is not read from there when the module moved to another app", %{tmp_dir: dir} do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))

      write(dir, %{
        "apps/attic/lib/attic.ex" => "defmodule Attic do\nend\n",
        "apps/back/lib/old.ex" => @old_untagged,
        "apps/front/lib/run.ex" => String.replace(@attic, "Attic", "Front.Run"),
        "apps/vault/lib/new.ex" => "defmodule New do\nend\n"
      })

      # Elixir warns that the module is defined twice.
      assert {0, [], _} = compile(Path.join(dir, "apps/back"))
      assert {0, [], _} = compile(dir, ["--warnings-as-errors"])
    end

    test "is not read from there when the module moved to an app not declared either", %{
      tmp_dir: dir
    } do
      File.rm!(Path.join(dir, "apps/vault/lib/old.ex"))

      write(dir, %{
        "apps/vault/lib/new.ex" => "defmodule New do\nend\n",
        "apps/well/mix.exs" => mix_exs(:well, @shared),
        "apps/well/lib/old.ex" => @old_untagged
      })

      # Both apps have the module now.
      assert {0, [], _} = compile(Path.join(dir, "apps/well"))
      assert File.exists?(Path.join(dir, "_build/dev/lib/vault/ebin/Elixir.Old.beam"))
      assert {0, [], _} = compile(Path.join(dir, "apps/attic"), ["--warnings-as-errors"])
    end
  end

  # The dependency `legacy` is in the umbrella's `_build`, but only some apps declare it.
  describe "a strict call of a dependency that not every app declares" do
    @legacy_dep "{:legacy, path: \"../../legacy\"}"

    defp legacy(dir, apps, config, source, call) do
      files =
        for {app, deps, calls?} <- apps,
            {file, content} <- app_files(app, deps, calls? && call),
            into: %{} do
          {"apps/#{app}/#{file}", content}
        end

      umbrella(
        dir,
        Map.merge(files, %{
          ".debt_ceiling.exs" => config,
          "legacy/mix.exs" => """
          defmodule Legacy.MixProject do
            use Mix.Project
            def project, do: [app: :legacy, version: "0.1.0", prune_code_paths: false]
          end
          """,
          "legacy/lib/legacy.ex" => source
        })
      )

      for app <- ["back", "front"], do: File.rm_rf!(Path.join([dir, "apps", app]))
    end

    defp app_files(app, deps, call) do
      deps =
        Enum.map(deps, &if(&1 == :legacy, do: @legacy_dep, else: "{:#{&1}, in_umbrella: true}"))

      module = Macro.camelize(to_string(app))

      %{
        "mix.exs" => mix_exs(app, @shared <> ", deps: [#{Enum.join(deps, ", ")}]"),
        "lib/#{app}.ex" =>
          "defmodule #{module} do\n  @compile {:no_warn_undefined, Legacy}\n  def run, do: #{call || ":ok"}\nend\n"
      }
    end

    @doc_tagged """
    defmodule Legacy do
      @doc debt: [strict: true, reason: "old"]
      def get(url, headers \\\\ [], opts \\\\ []), do: {url, headers, opts}
    end
    """
    @config_tag ~s([debt_tags: [{{Legacy, :get, 2}, strict: true, reason: "old"}]])

    for {name, config, source, tag_file} <- [
          {"a doc tag", "[]", @doc_tagged, "legacy/lib/legacy.ex"},
          {"a config tag, with default arguments", @config_tag,
           String.replace(@doc_tagged, ~r/  @doc.*\n/, ""), ".debt_ceiling.exs"}
        ] do
      @case {config, source, tag_file}

      test "is decided past an app that does not: #{name}", %{tmp_dir: dir} do
        {config, source, tag_file} = @case
        apps = [{:one, [:legacy], true}, {:two, [:one], false}, {:three, [:legacy, :two], true}]
        # Two has the dependency through one; four has it in no way.
        legacy(dir, apps ++ [{:four, [], false}], config, source, "Legacy.get(1, [])")
        three = ["apps/three/lib/three.ex", "Three.run/0", "Legacy.get/3"]
        baseline(dir, [{[tag_file, "(tag)", "Legacy.get/3"], 1}, {three, 1}])
        assert_decided(dir, "One.run/0", "This raises its ceiling 2 -> 3 (the tag counts as one)")
      end

      # Mix compiles `other` before `mid`, and after it when it depends on `xx`.
      for {order, more} <- [before: [], after: [:xx]] do
        @apps [{:mid, [:legacy], true}, {:other, more, true}] ++ Enum.map(more, &{&1, [], false})

        test "is decided when the other callers do not and come #{order}: #{name}", %{
          tmp_dir: dir
        } do
          {config, source, tag_file} = @case
          legacy(dir, @apps, config, source, "Legacy.get(1, [])")
          tag = {[tag_file, "(tag)", "Legacy.get/3"], 1}
          other = {["apps/other/lib/other.ex", "Other.run/0", "Legacy.get/3"], 1}

          baseline(dir, [tag, other])

          output =
            assert_decided(
              dir,
              "Mid.run/0",
              "This raises its ceiling 2 -> 3 (the tag counts as one)"
            )

          order = ~r/==> (mid|other)$/m |> Regex.scan(output) |> Enum.map(&List.last/1)

          assert order ==
                   if(unquote(order) == :after, do: ["mid", "other"], else: ["other", "mid"])

          baseline(dir, [tag, other, {["apps/mid/lib/gone.ex", "Gone.run/0", "Legacy.get/3"], 1}])
          File.rm_rf!(Path.join(dir, "_build"))
          moved = "debt: Mid.run/0 now calls Legacy.get/3 (old).\n  "

          for _run <- 1..2 do
            assert {0, lines, _} = compile(dir, ["--warnings-as-errors"])

            assert Enum.count(lines, &String.starts_with?(&1, moved <> "Its ceiling of 3 holds")) ==
                     1
          end
        end
      end
    end

    # From nothing, and again; returns the first compile's output.
    defp assert_decided(dir, caller, effect) do
      line = "debt: #{caller} now calls Legacy.get/3 (old).\n  #{effect}"

      [first, _again] =
        for _run <- 1..2 do
          assert {1, lines, output} = compile(dir, ["--warnings-as-errors"])
          assert Enum.count(lines, &String.starts_with?(&1, line)) == 1
          output
        end

      first
    end
  end
end
