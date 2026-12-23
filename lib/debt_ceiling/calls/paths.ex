defmodule DebtCeiling.Calls.Paths do
  @moduledoc false
  # Where the call records are, and the root that the paths in them are relative to.
  #
  # Two application env keys, internal and for tests only, override where records go:
  # `:debt_ceiling, :calls_dir` (the calls directory) and `:debt_ceiling, :root` (the directory record
  # paths are relative to).

  @doc false
  # The directory record paths are relative to: the `:root` env override, else the umbrella root
  # when the current Mix project is an umbrella child (its lockfile lives in an ancestor directory that
  # has a `mix.exs`), else the current directory.
  @spec root() :: Path.t()
  def root do
    case Application.fetch_env(:debt_ceiling, :root) do
      {:ok, root} when is_binary(root) -> Path.expand(root)
      _ -> mix_root(File.cwd!())
    end
  end

  defp mix_root(cwd) do
    with true <- mix_project?(),
         lockfile when is_binary(lockfile) <- Mix.Project.config()[:lockfile],
         dir = lockfile |> Path.expand(cwd) |> Path.dirname(),
         {:ok, _} <- relative(cwd, dir),
         true <- File.regular?(Path.join(dir, "mix.exs")) do
      dir
    else
      _ -> cwd
    end
  end

  @doc false
  # The calls directory: the `:calls_dir` env override, else `debt_ceiling/calls` under the current
  # Mix project's build path, else nil (no Mix project: nothing is recorded).
  @spec calls_dir() :: Path.t() | nil
  def calls_dir do
    case Application.fetch_env(:debt_ceiling, :calls_dir) do
      {:ok, dir} when is_binary(dir) ->
        Path.expand(dir)

      _ ->
        if mix_project?(),
          do: Path.expand(Path.join(Mix.Project.build_path(), "debt_ceiling/calls"))
    end
  end

  @doc false
  # Mix may be absent (plain `elixirc`) or not running a project.
  @spec mix_project?() :: boolean()
  def mix_project? do
    Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil
  catch
    :exit, _ -> false
  end

  @doc false
  # `file` relative to `root`, with `/`, when it is inside it (not the root itself); `:error` otherwise.
  @spec relative(Path.t(), Path.t()) :: {:ok, String.t()} | :error
  def relative(file, root) do
    file = Path.split(Path.expand(file))
    root = Path.split(Path.expand(root))

    if length(file) > length(root) and List.starts_with?(file, root),
      do: {:ok, Enum.join(Enum.drop(file, length(root)), "/")},
      else: :error
  end
end
