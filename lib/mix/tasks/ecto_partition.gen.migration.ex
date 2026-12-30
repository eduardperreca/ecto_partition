defmodule Mix.Tasks.EctoPartition.Gen.Migration do
  @shortdoc "Generates a migration for a new partitioned table"

  @moduledoc """
  Generates a migration that creates a range-partitioned table and its first
  partitions, so inserts work before the app starts.

      mix ecto_partition.gen.migration events
      mix ecto_partition.gen.migration events --column inserted_at --interval month --premake 3
      mix ecto_partition.gen.migration events --column day --type date
      mix ecto_partition.gen.migration events --type uuid

  The table gets a `bigserial` id and the partition column, both in the
  primary key. With `--type uuid` it gets only a `uuid` id, which is the
  primary key and the partition column, and has to be filled with UUIDv7s.
  Add your own columns to the generated file.

  ## Options

    * `--column` - the partition column. Default `inserted_at`, or `id` with
      `--type uuid`.
    * `--type` - the type of the partition column: `utc_datetime_usec`,
      `utc_datetime`, `naive_datetime`, `naive_datetime_usec`, `date` or `uuid`.
      Default `utc_datetime_usec`.
    * `--interval` - `day`, `week`, `month` or `year`. Default `month`.
    * `--premake` - periods to create after the current one. Default `3`.
    * `-r`, `--repo` - the repo. Default: the app's `:ecto_repos`.
    * `--migrations-path` - where to write the file. Default: the repo's
      `priv/repo/migrations`.
  """

  use Mix.Task

  import Mix.Generator

  @types ~w(utc_datetime_usec utc_datetime naive_datetime naive_datetime_usec date uuid)

  @switches [
    column: :string,
    type: :string,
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

    column = if opts[:type] == "uuid", do: "id", else: "inserted_at"
    defaults = [column: column, type: "utc_datetime_usec", interval: "month", premake: 3]
    [column, type, interval, premake] = for {key, value} <- defaults, do: opts[key] || value
    validate!(table, column, type, interval, premake)

    for repo <- Mix.Ecto.parse_repo(args) do
      Mix.Ecto.ensure_repo(repo, args)
      path = opts[:migrations_path] || Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
      name = "create_#{table}"

      if Path.wildcard(Path.join(path, "*_#{name}.exs")) != [] do
        Mix.raise("there is already a migration named #{name} in #{path}")
      end

      stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
      file = Path.join(path, "#{stamp}_#{name}.exs")
      mod = Module.concat([repo, Migrations, Macro.camelize(name)])

      create_file(
        file,
        migration_template(
          mod: mod,
          table: table,
          column: column,
          type: type,
          interval: interval,
          premake: premake
        )
      )

      file
    end
  end

  defp validate!(table, column, type, interval, premake) do
    for name <- [table, column], not Regex.match?(~r/^[a-z_][a-z0-9_]*$/, name) do
      Mix.raise("#{inspect(name)} is not a plain lowercase identifier")
    end

    unless type in @types, do: Mix.raise("--type must be one of: #{Enum.join(@types, ", ")}")

    unless interval in ~w(day week month year),
      do: Mix.raise("--interval must be day, week, month or year")

    if premake < 0, do: Mix.raise("--premake must be 0 or more")
  end

  embed_template(:migration, """
  defmodule <%= inspect(@mod) %> do
    use Ecto.Migration

    def up do
      create table(:<%= @table %>, primary_key: false, options: "PARTITION BY RANGE (<%= @column %>)") do
  <%= if @type != "uuid" do %>        add :id, :bigserial, primary_key: true
  <% end %>        add :<%= @column %>, :<%= @type %>, primary_key: true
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
