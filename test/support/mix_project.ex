defmodule DebtCeiling.Test.MixProject do
  @moduledoc false
  # A throwaway Mix project compiled by a `mix` of its own, with this package's compiled modules on the
  # code path (as a dependency would be, without compiling the package again for each project).

  @doc "Writes `files` (path => content) under `dir`."
  def write(dir, files) do
    for {path, content} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    dir
  end

  @doc "A `mix.exs` with the tracer and the compiler; `options` is source added to the project's list."
  def mix_exs(app, options \\ "", elixirc_options \\ "") do
    """
    defmodule #{Macro.camelize(to_string(app))}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{app},
          version: "0.1.0",
          prune_code_paths: false,
          consolidate_protocols: false,
          compilers: Mix.compilers() ++ [:debt_ceiling],
          elixirc_options: [tracers: [DebtCeiling.Tracer]#{elixirc_options}]#{options}
        ]
      end
    end
    """
  end

  @doc """
  Runs `mix args` in `dir`, in the environment `mix_env` (nil for the default); returns
  `{output, exit status}`, with stderr merged into the output in no fixed order. `env` is added to the
  environment variables.
  """
  def mix(dir, args, mix_env \\ nil, env \\ []),
    do:
      elixir(
        dir,
        ["-pa", Application.app_dir(:debt_ceiling, "ebin"), "-S", "mix" | args],
        mix_env,
        env
      )

  @doc "As `mix/3`, for a project that has this package only if its own `mix.exs` says so."
  def mix_alone(dir, args, mix_env \\ nil), do: elixir(dir, ["-S", "mix" | args], mix_env, [])

  defp elixir(dir, args, mix_env, env) do
    System.cmd(System.find_executable("elixir"), args,
      cd: dir,
      stderr_to_stdout: true,
      env:
        [{"MIX_ENV", mix_env}, {"MIX_BUILD_PATH", nil}, {"MIX_TARGET", nil}, {"NO_COLOR", "1"}] ++
          env
    )
  end

  @doc """
  The messages of `output` from the debt compiler, with their indented second lines: the warnings in
  the order printed, then the summary of known calls. The summary goes to stdout and the warnings to
  stderr, so which of them comes first in the merged output is up to the operating system.
  """
  def debt_lines(output) do
    output
    |> String.split("\n")
    |> Enum.chunk_while(
      nil,
      fn line, open ->
        cond do
          String.starts_with?(line, "debt: ") and open -> {:cont, open, line}
          String.starts_with?(line, "debt: ") -> {:cont, line}
          open && String.starts_with?(line, "  ") -> {:cont, open <> "\n" <> line, nil}
          open -> {:cont, open, nil}
          true -> {:cont, nil}
        end
      end,
      fn open -> if open, do: {:cont, open, nil}, else: {:cont, nil} end
    )
    |> Enum.sort_by(&(&1 =~ ~r/\Adebt: \d+ known call sites? /))
  end
end
