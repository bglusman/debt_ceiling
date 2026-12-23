defmodule DebtCeiling.GitExecutableTest do
  use ExUnit.Case, async: false

  alias DebtCeiling.Git
  alias DebtCeiling.Test.GitRepo

  setup do
    repo = GitRepo.new()
    GitRepo.write(repo, "a.txt", "one\n")
    GitRepo.commit(repo, "initial")
    previous = Application.fetch_env(:debt_ceiling, :git_executable)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:debt_ceiling, :git_executable, value)
        :error -> Application.delete_env(:debt_ceiling, :git_executable)
      end

      GitRepo.cleanup(repo)
    end)

    %{repo: repo}
  end

  test "a missing git binary is reported", %{repo: repo} do
    Application.put_env(:debt_ceiling, :git_executable, "debt_ceiling_no_such_git_binary")
    message = "git is not installed or not on the PATH."
    assert {:error, ^message} = Git.rev_parse(repo, "main")
    assert {:error, ^message} = Git.show(repo, "main", "a.txt")
  end

  test "the configured executable is used", %{repo: repo} do
    git = System.find_executable("git")
    Application.put_env(:debt_ceiling, :git_executable, git)
    assert {:ok, _} = Git.rev_parse(repo, "main")
  end
end
