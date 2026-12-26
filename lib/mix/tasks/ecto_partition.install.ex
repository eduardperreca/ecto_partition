if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.EctoPartition.Install do
    @shortdoc "Adds EctoPartition to your supervision tree"

    @moduledoc """
    Adds `{EctoPartition, repo: MyApp.Repo, tables: []}` to your application's
    supervision tree, after the repo. Run it through Igniter:

        mix igniter.install ecto_partition

    Then add your tables to `:tables`, and generate their migrations with
    `mix ecto_partition.gen.migration`.

    ## Options

      * `-r`, `--repo` - the repo to use, if the app has more than one.
    """

    use Igniter.Mix.Task

    alias Igniter.Libs.Ecto, as: EctoLib
    alias Igniter.Project.Application, as: ProjectApplication
    alias Igniter.Project.Module, as: ProjectModule

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :ecto_partition,
        schema: [repo: :string],
        aliases: [r: :repo],
        example: "mix igniter.install ecto_partition"
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      {igniter, repo} =
        case igniter.args.options[:repo] do
          nil -> EctoLib.select_repo(igniter)
          repo -> {igniter, ProjectModule.parse(repo)}
        end

      if repo do
        igniter
        |> ProjectApplication.add_new_child(
          {EctoPartition, repo: repo, tables: []},
          after: [repo]
        )
        |> Igniter.add_notice("""
        EctoPartition was added to your supervision tree with no tables.
        Add them to :tables, for example:

            tables: [[table: "events", column: :inserted_at, interval: :month, premake: 3]]

        and create each table with: mix ecto_partition.gen.migration events
        """)
      else
        Igniter.add_issue(igniter, "No Ecto repo found. Create one first, then run this again.")
      end
    end
  end
else
  defmodule Mix.Tasks.EctoPartition.Install do
    @shortdoc "Adds EctoPartition to your supervision tree (needs igniter)"
    @moduledoc "Needs the `igniter` package. See `mix help igniter.install`."
    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.raise("""
      mix ecto_partition.install needs igniter. Run it as

          mix igniter.install ecto_partition

      or add the child spec by hand, see the README.
      """)
    end
  end
end
