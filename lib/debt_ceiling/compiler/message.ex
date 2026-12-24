defmodule DebtCeiling.Compiler.Message do
  @moduledoc false
  # One message of the `:debt_ceiling` compiler: the text it prints, and the places (files relative to
  # the root, with a line or 0) editors show it at. A message without a place is about the config. One
  # with `print?: false` is for editors only. One with `reported?: true` is also in the report of the
  # package's own task that started the compile, which prints it only if it is an error.

  alias Mix.Task.Compiler.Diagnostic

  @enforce_keys [:text]
  defstruct [
    :text,
    severity: :warning,
    places: [{".debt_ceiling.exs", 0}],
    print?: true,
    reported?: false
  ]

  @type place :: {Path.t(), non_neg_integer()}
  @type t :: %__MODULE__{
          text: String.t(),
          severity: :warning | :error,
          places: [place()],
          print?: boolean(),
          reported?: boolean()
        }

  @doc false
  # The text as it is printed and shown by an editor: a tag's reason, a file name or the like may hold
  # an escape or a line a CI reads as a command, so each line is escaped like the report's.
  @spec printable(t()) :: String.t()
  def printable(%__MODULE__{text: text}), do: DebtCeiling.Words.escape_lines(text)

  @doc false
  # A diagnostic for each place. Mix does not print a custom compiler's diagnostics, nor fail a build
  # for a warning or an error among them.
  @spec diagnostics(t(), Path.t()) :: [Diagnostic.t()]
  def diagnostics(%__MODULE__{} = message, root) do
    for {file, line} <- message.places do
      %Diagnostic{
        compiler_name: "debt_ceiling",
        file: Path.expand(file, root),
        message: printable(message),
        position: line,
        severity: message.severity
      }
    end
  end
end
