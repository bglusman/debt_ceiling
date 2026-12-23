defmodule DebtCeiling.Compiler.Manifest do
  @moduledoc false
  # What the `:debt_ceiling` compiler keeps for an app between runs:
  #
  #   * `files`: for each file the compile it saw last (so that it knows which files were just compiled)
  #     and the private definitions tagged in it;
  #   * `missing`: the files that had no call record, with their mtimes;
  #   * `undecided`: the baseline keys of its new calls that apps compiled later decide, each with
  #     whether warnings were errors for the app and the tag, as a later app may not declare the callee
  #     (nil when the tag may be gone, see `DebtCeiling.Compiler.Check`);
  #   * `source_paths`: where the app's source is in this environment, relative to the root;
  #   * `vm`: which Erlang VM wrote it, as the undecided calls and the source paths are only for the
  #     apps that the same `mix` command compiles next;
  #   * `diagnostics`: those of the last run, for editors.
  #
  # It is a cache: one that is missing, corrupt, of another shape or written by another package version
  # reads as empty, and every file then counts as just compiled.

  alias DebtCeiling.{AtomicFile, Calls}
  alias DebtCeiling.Tags.Tag

  defstruct files: %{}, missing: %{}, undecided: %{}, source_paths: nil, vm: nil, diagnostics: []

  @type file :: %{compiled_at: integer(), private_tags: [{pos_integer(), String.t()}]}
  @type t :: %__MODULE__{
          files: %{String.t() => file()},
          missing: %{String.t() => integer() | nil},
          undecided: %{[String.t()] => {boolean(), Tag.t() | nil}},
          source_paths: [String.t()] | nil,
          vm: integer() | nil,
          diagnostics: [Mix.Task.Compiler.Diagnostic.t()]
        }

  @tag :debt_ceiling_manifest

  @doc false
  @spec read(Path.t()) :: t()
  def read(path) do
    version = Calls.version()

    with {:ok, binary} <- File.read(path),
         {@tag, ^version, %__MODULE__{} = manifest} <- decode(binary),
         true <- manifest?(manifest) do
      manifest
    else
      _ -> %__MODULE__{}
    end
  end

  # Not `:safe`: written only by this package under `_build/`, and it may name atoms not loaded yet.
  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :corrupt
  end

  # A manifest written before the package's code changed, under the same version, may have other keys.
  defp manifest?(manifest) do
    Enum.sort(Map.keys(manifest)) == Enum.sort(Map.keys(%__MODULE__{})) and
      is_map(manifest.files) and Enum.all?(Map.values(manifest.files), &file?/1) and
      is_map(manifest.missing) and is_list(manifest.diagnostics) and
      (manifest.source_paths == nil or is_list(manifest.source_paths)) and
      is_map(manifest.undecided) and Enum.all?(manifest.undecided, &undecided?/1)
  end

  defp file?(%{compiled_at: _, private_tags: tags}), do: is_list(tags)
  defp file?(_other), do: false

  defp undecided?({[_ | _], {warnings_as_errors?, tag}}),
    do: is_boolean(warnings_as_errors?) and (tag == nil or is_struct(tag, Tag))

  defp undecided?(_other), do: false

  # When this VM started. The pid would not do: in a container each may have the same.
  defp vm, do: :erlang.system_info(:start_time) + :erlang.time_offset()

  @doc false
  # Whether this VM wrote the manifest.
  @spec this_vm?(t()) :: boolean()
  def this_vm?(%__MODULE__{vm: vm}), do: vm == vm()

  @doc false
  # Whether a record was written since this VM started.
  @spec since_start?(Calls.t()) :: boolean()
  def since_start?(%{compiled_at: at}), do: at >= vm()

  @doc false
  # Whether the app's compiler saw the record, of one of its files, after a compile that succeeded. An
  # incomplete record is then all there will be; otherwise its compile failed, and Mix compiles the file
  # again.
  @spec vouches?(t(), Calls.t()) :: boolean()
  def vouches?(%__MODULE__{files: files}, %{file: file, compiled_at: at}),
    do: files[file][:compiled_at] == at

  @doc false
  @spec write(Path.t(), t()) :: :ok | {:error, String.t()}
  def write(path, %__MODULE__{} = manifest) do
    manifest = %{manifest | vm: vm()}

    case File.mkdir_p(Path.dirname(path)) do
      :ok -> AtomicFile.write(path, :erlang.term_to_binary({@tag, Calls.version(), manifest}))
      {:error, reason} -> {:error, to_string(:file.format_error(reason))}
    end
  end
end
