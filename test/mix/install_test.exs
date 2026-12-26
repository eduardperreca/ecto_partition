defmodule Mix.Tasks.EctoPartition.InstallTest do
  use ExUnit.Case

  import Igniter.Test

  @files %{
    "lib/test/repo.ex" => """
    defmodule Test.Repo do
      use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
    end
    """,
    "lib/test/application.ex" => """
    defmodule Test.Application do
      use Application

      def start(_type, _args) do
        children = [Test.Repo, TestWeb.Endpoint]
        Supervisor.start_link(children, strategy: :one_for_one)
      end
    end
    """
  }

  test "adds the child spec after the repo" do
    test_project(files: @files)
    |> Igniter.compose_task("ecto_partition.install", [])
    |> assert_has_patch("lib/test/application.ex", """
    5 - |    children = [Test.Repo, TestWeb.Endpoint]
      5 + |    children = [Test.Repo, {EctoPartition, [repo: Test.Repo, tables: []]}, TestWeb.Endpoint]
    """)
  end

  test "reports a missing repo" do
    igniter =
      test_project(files: Map.delete(@files, "lib/test/repo.ex"))
      |> Igniter.compose_task("ecto_partition.install", [])

    assert [issue] = igniter.issues
    assert issue =~ "No Ecto repo found"
  end
end
