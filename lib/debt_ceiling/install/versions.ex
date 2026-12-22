defmodule DebtCeiling.Install.Versions do
  @moduledoc false
  # The Elixir and OTP versions a project's CI workflow should use, for `mix debt_ceiling.install`.

  @version_files [".tool-versions", "mise.toml", ".mise.toml"]

  @type t :: %{elixir: String.t(), otp: String.t(), comment: String.t()}

  @doc false
  # The files other than workflows that may name the versions, the first to look in first.
  @spec version_files() :: [String.t()]
  def version_files, do: @version_files

  @doc false
  # The versions the first of `files` (path and content) names plainly, else those of this VM.
  # `comment` says where they come from.
  @spec find([{String.t(), String.t()}]) :: t()
  def find(files), do: Enum.find_value(files, &named/1) || running()

  defp named({path, text}) do
    versions =
      if Path.extname(path) in [".yml", ".yaml"], do: workflow(text), else: version_file(text)

    with {elixir, otp} <- versions,
         do: %{elixir: elixir, otp: otp, comment: "From #{path}."}
  end

  # `elixir 1.18.2-otp-27` or `elixir = "1.18.2-otp-27"`. The newest patch release will do, so an old
  # one is not pinned.
  defp version_file(text) do
    line =
      ~r/^\s*"?(elixir|erlang)"?(?:\s*=\s*|\s+)["']?(\d+)(?:\.(\d+))?([\w.-]*)["']?\s*(?:#.*)?$/m

    tools =
      for [tool, major, minor, rest] <- Regex.scan(line, text, capture: :all_but_first),
          into: %{},
          do: {tool, {major, minor, rest}}

    with {major, minor, rest} when minor != "" <- tools["elixir"],
         false <- rest =~ "-rc" or rest =~ "-dev",
         otp when is_binary(otp) <- otp(tools["erlang"], rest) do
      {"#{major}.#{minor}", otp}
    else
      _ -> nil
    end
  end

  defp otp({major, _minor, rest}, _elixir), do: if(rest =~ "-rc", do: nil, else: major)

  defp otp(nil, elixir) do
    with [_, major] <- Regex.run(~r/-otp-(\d+)\z/, elixir), do: major
  end

  # The versions setup-beam is given, when the workflow has one of each, written out: an expression is
  # not a version.
  defp workflow(text) do
    with [elixir] <- literals(text, "elixir-version"),
         [otp] <- literals(text, "otp-version"),
         do: {elixir, otp},
         else: (_ -> nil)
  end

  defp literals(text, key) do
    ~r/^[\s-]*#{key}:[ \t]*(.*?)[ \t]*(?:[ \t]#.*)?\r?$/m
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [value] -> value |> String.trim("\"") |> String.trim("'") end)
    |> Enum.uniq()
    |> case do
      [value] -> if value =~ ~r/\A[~>= ]*\d[\w.-]*\z/, do: [value], else: []
      other -> other
    end
  end

  # A pre-release is named in full: there may be no release of its version yet.
  defp running do
    version = Version.parse!(System.version())

    elixir =
      if version.pre == [], do: "#{version.major}.#{version.minor}", else: System.version()

    %{
      elixir: elixir,
      otp: System.otp_release(),
      comment: "The versions the installer ran on; use the ones your project is deployed with."
    }
  end
end
