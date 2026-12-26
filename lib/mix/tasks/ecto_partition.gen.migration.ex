defmodule Mix.Tasks.EctoPartition.Gen.Migration do
  @shortdoc "Generates a migration for a new partitioned table"

  @moduledoc """
  Generates a migration that creates a range-partitioned table and its first
  partitions, so inserts work before the app starts.

      mix ecto_partition.gen.migration events
      mix ecto_partition.gen.migration events --column inserted_at --interval month --premake 3

  The table gets a `bigserial` id and the partition column, both in the
  primary key. Add your own columns to the generated file.

  ## Options

    * `--column` - the partition column. Default `inserted_at`.
    * `--interval` - `day`, `week` or `month`. Default `month`.
    * `--premake` - periods to create after the current one. Default `3`.
    * `-r`, `--repo` - the repo. Default: the app's `:ecto_repos`.
    * `--migrations-path` - where to write the file. Default: the repo's
      `priv/repo/migrations`.
  """

  use Mix.Task

  import Mix.Generator

  @switches [
    column: :string,
    interval: :string,
    premake: :integer,
    repo: [:string, :keep],
    migrations_path: :string
  ]

  @impl true
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches, aliases: [r: :repo])

    table =
      case positional do
        [table] -> table
        _ -> Mix.raise("expected the table name, e.g. mix ecto_partition.gen.migration events")
      end

    column = opts[:column] || "inserted_at"
    interval = opts[:interval] || "month"
    premake = opts[:premake] || 3
    validate!(table, column, interval, premake)

    for repo <- Mix.Ecto.parse_repo(args) do
      Mix.Ecto.ensure_repo(repo, args)
      path = opts[:migrations_path] || Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
      name = "create_#{table}"

      if Path.wildcard(Path.join(path, "*_#{name}.exs")) != [] do
        Mix.raise("there is already a migration named #{name} in #{path}")
      end

      file = Path.join(path, "#{timestamp()}_#{name}.exs")
      mod = Module.concat([repo, Migrations, Macro.camelize(name)])

      create_file(
        file,
        migration_template(
          mod: mod,
          table: table,
          column: column,
          interval: interval,
          premake: premake
        )
      )

      file
    end
  end

  defp validate!(table, column, interval, premake) do
    for name <- [table, column], not Regex.match?(~r/^[a-z_][a-z0-9_]*$/, name) do
      Mix.raise("#{inspect(name)} is not a plain lowercase identifier")
    end

    unless interval in ~w(day week month), do: Mix.raise("--interval must be day, week or month")
    if premake < 0, do: Mix.raise("--premake must be 0 or more")
  end

  defp timestamp do
    {{y, m, d}, {hh, mm, ss}} = :calendar.universal_time()
    :io_lib.format("~4..0B~2..0B~2..0B~2..0B~2..0B~2..0B", [y, m, d, hh, mm, ss]) |> to_string()
  end

  embed_template(:migration, """
  defmodule <%= inspect(@mod) %> do
    use Ecto.Migration

    def up do
      create table(:<%= @table %>, primary_key: false, options: "PARTITION BY RANGE (<%= @column %>)") do
        add :id, :bigserial, primary_key: true
        add :<%= @column %>, :utc_datetime_usec, primary_key: true
      end

      # Create the first partitions now, so inserts work before the app starts.
      flush()

      EctoPartition.maintain(repo(), [
        [table: "<%= @table %>", column: :<%= @column %>, interval: :<%= @interval %>, premake: <%= @premake %>]
      ])
    end

    # Dropping the parent drops its partitions.
    def down do
      drop table(:<%= @table %>)
    end
  end
  """)
end
