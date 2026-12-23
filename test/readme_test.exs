defmodule DebtCeiling.ReadmeTest do
  use ExUnit.Case, async: true

  alias DebtCeiling.{Config, Runner}

  @root Path.expand("..", __DIR__)
  @readme Path.join(@root, "README.md")
  @guides @root |> Path.join("guides/*.md") |> Path.wildcard() |> Enum.sort()
  @docs [@readme | @guides] ++ [Path.join(@root, "CHANGELOG.md")]

  # Every ```elixir block of the README and the guides that is a whole `.debt_ceiling.exs` (it starts
  # with `[`).
  defp config_examples do
    for file <- [@readme | @guides],
        text <- Regex.scan(~r/```elixir\n(\[.*?)```/s, File.read!(file), capture: :all_but_first),
        do: hd(text)
  end

  # The lines of `file` outside code blocks.
  defp prose(file) do
    {lines, _} =
      file
      |> File.read!()
      |> String.split("\n")
      |> Enum.reduce({[], false}, fn line, {acc, fenced?} ->
        cond do
          String.starts_with?(line, "```") -> {acc, not fenced?}
          fenced? -> {acc, fenced?}
          true -> {[line | acc], fenced?}
        end
      end)

    Enum.reverse(lines)
  end

  defp headings(file) do
    for "#" <> _ = line <- prose(file), [_, title] = Regex.run(~r/^#+\s+(.*)$/, line), do: title
  end

  # GitHub and ExDoc make the same id from a heading made of plain words: lowercase, joined by `-`.
  defp id(title), do: title |> String.downcase() |> String.replace(" ", "-")

  defp links(file) do
    for line <- prose(file),
        [_, target] <- Regex.scan(~r/\]\(([^)\s]+)\)/, line),
        not String.starts_with?(target, ["http://", "https://", "mailto:"]),
        do: target
  end

  test "the README opens with the pointer to the Ruby gem" do
    assert @readme |> File.read!() |> String.split("\n") |> hd() ==
             "Looking for the Ruby gem? See the " <>
               "[master branch](https://github.com/bglusman/debt_ceiling/tree/master)."
  end

  test "the README is about 150 lines" do
    lines = @readme |> File.read!() |> String.split("\n") |> length()
    assert lines in 100..170
  end

  test "every .debt_ceiling.exs example in the README and the guides loads" do
    %{tmp_dir: dir} = DebtCeiling.Test.TmpDir.unique(%{})
    examples = config_examples()
    assert length(examples) >= 3

    for text <- examples do
      assert {:ok, keyword} = Config.eval_string(text, ".debt_ceiling.exs")
      assert {:ok, %Config{}} = Config.from_keyword(keyword, dir), text
    end
  end

  test "the page the no-config message points to has the first rule" do
    assert Runner.no_config_message() =~ "see the README"
    assert "Your first rule" in headings(@readme)
    assert "The config file" in headings(Path.join(@root, "guides/configuration.md"))
  end

  test "the four guides are in the ExDoc extras and in the package" do
    config = Mix.Project.config()
    guides = Enum.map(@guides, &Path.relative_to(&1, @root))

    assert guides ==
             ~w(guides/ci.md guides/configuration.md guides/custom-sources.md guides/debt-tags.md)

    assert guides -- config[:docs].()[:extras] == []
    assert "guides" in config[:package][:files]
  end

  test "every internal link has a target, on GitHub and on hexdocs" do
    for file <- @docs, target <- links(file) do
      {path, anchor} =
        case String.split(target, "#", parts: 2) do
          [path, anchor] -> {path, anchor}
          [path] -> {path, nil}
        end

      linked =
        if path == "", do: file, else: file |> Path.dirname() |> Path.join(path) |> Path.expand()

      where = "#{Path.relative_to(file, @root)} links to #{target}"

      assert File.regular?(linked), "#{where}: no such file"

      # ExDoc turns a link to a `.md` extra into a page of its own; any other file is not in the docs.
      assert Path.extname(linked) == ".md" and linked in @docs, "#{where}: not a page of the docs"

      if anchor do
        ids = linked |> headings() |> Enum.map(&id/1)
        assert anchor in ids, "#{where}: no heading with that id (it has #{inspect(ids)})"
      end
    end
  end

  test "a heading that is linked to is plain words, so its id is the same on GitHub and ExDoc" do
    anchors =
      for file <- @docs,
          target <- links(file),
          [_path, anchor] <- [String.split(target, "#", parts: 2)],
          do: anchor

    assert anchors != []

    for anchor <- anchors do
      assert anchor =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, "##{anchor} is not plain words joined by -"
    end
  end
end
