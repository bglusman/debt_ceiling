defmodule DebtCeiling.Context do
  @moduledoc """
  What a source is given to find debt: the project, the rule being run and the files in scope.

  `files` are relative to `root` with `/` separators. `changed_files` is `nil` without a base, and with
  `--base` the files changed since the base side: on a merge ref (CI) the PR's commits, and locally the
  working tree's changes since the merge base, uncommitted and untracked files included. `cache_dir`
  is `_build/debt_ceiling/cache`, shared by sources: keep a source's files in a subdirectory named
  after it (the ledger's base-side cache is `cache_dir/ledger`). `once` is internal.

  `read_file/2` and `parse_file/3` read a file of `files` and parse it as Elixir. A source that does so
  gets the errors of the built-in pattern source, and the rules of a run share the work: a file is kept for the rules that run after the one that
  reads it, up to a limit, and read again past it.
  """

  alias DebtCeiling.{Config, Rule}
  alias DebtCeiling.Runner.Once

  @enforce_keys [:root, :config, :rule, :cache_dir, :today]
  defstruct [:root, :config, :rule, :cache_dir, :today, files: [], changed_files: nil, once: nil]

  @type t :: %__MODULE__{
          root: String.t(),
          config: Config.t(),
          rule: Rule.t(),
          files: [String.t()],
          changed_files: [String.t()] | nil,
          cache_dir: String.t(),
          today: Date.t(),
          once: term()
        }

  @doc """
  The text of `file` (a path of `files`, relative to `root`).

  `{:error, message}` when it cannot be read or is not valid UTF-8; the message names the file
  (`"lib/a.ex: cannot be read: no such file or directory"`, `"lib/a.ex: not valid UTF-8"`). Return it from
  `findings/2` as it is: a file that could not be read must fail the rule, never count as no debt.
  """
  @spec read_file(t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def read_file(%__MODULE__{root: root, once: once}, file) do
    Once.file(once, root, file, {:read, root, file}, fn ->
      case File.read(Path.join(root, file)) do
        {:ok, source} ->
          if String.valid?(source),
            do: {{:ok, source}, byte_size(source)},
            else: {{:error, "#{file}: not valid UTF-8"}, 0}

        {:error, reason} ->
          {{:error, "#{file}: cannot be read: #{:file.format_error(reason)}"}, 0}
      end
    end)
  end

  @doc """
  The AST and the comments of the Elixir file `file`, as `Code.string_to_quoted_with_comments/2` gives
  them (`{:ok, ast, comments}`), without warnings.

  `opts` are that function's options (`columns: true`, `token_metadata: true`, a `literal_encoder:`); `file:`
  and `emit_warnings:` are set. The rules of a run share one parse for each file and options, and a function
  among them (a `literal_encoder:`) is the same option when it captures nothing: `&Mod.fun/2`, or an `fn`
  that uses no variable from outside it. The error is `read_file/2`'s, or `{:error, "lib/a.ex:12: missing terminator:
  end"}` for a file that does not parse: the file and the line, never a zero. Do not change the options
  between calls for the same file without need.
  """
  @spec parse_file(t(), String.t(), keyword()) ::
          {:ok, Macro.t(), [map()]} | {:error, String.t()}
  def parse_file(%__MODULE__{root: root, once: once} = ctx, file, opts \\ []) do
    parse = fn ->
      case read_file(ctx, file) do
        {:ok, source} -> {parse(source, file, opts), byte_size(source)}
        {:error, _message} = error -> {error, 0}
      end
    end

    # A function that captures nothing (`&Mod.fun/2`, or an `fn` that uses no outside variable) is the same
    # each time and keeps the result; one that captures a variable may be new each call, so it keeps none.
    if Enum.all?(opts, fn {_key, value} -> shareable?(value) end),
      do: Once.file(once, root, file, {:parse, root, file, Enum.sort(opts)}, parse),
      else: parse.() |> elem(0)
  end

  defp shareable?(value) when is_function(value),
    do:
      :erlang.fun_info(value, :type) == {:type, :external} or
        :erlang.fun_info(value, :env) == {:env, []}

  defp shareable?(value), do: is_atom(value) or is_number(value) or is_binary(value)

  defp parse(source, file, opts) do
    opts = Keyword.merge(opts, file: file, emit_warnings: false)

    case Code.string_to_quoted_with_comments(source, opts) do
      {:ok, ast, comments} ->
        {:ok, ast, comments}

      {:error, {location, message, token}} ->
        {:error, "#{file}:#{error_line(location)}: #{error_message(message, token)}"}
    end
  end

  # A mismatched delimiter reports the opening line as `line` and the bad token's as `end_line`.
  defp error_line(location) when is_list(location),
    do: Keyword.get(location, :end_line) || Keyword.get(location, :line)

  defp error_line(line), do: line

  defp error_message({prefix, suffix}, token), do: String.trim(prefix <> token <> suffix)
  defp error_message(message, token), do: String.trim(message <> token)
end
