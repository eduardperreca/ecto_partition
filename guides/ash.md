# Using it with Ash

AshPostgres can create a partitioned table, and leaves creating and dropping the
partitions to you. This guide was tried with `ash` 3.43 and `ash_postgres` 2.16 on
Postgres 18.

## The resource

Partition by a UUIDv7 `id`, so it stays the only primary key and other resources can
reference it with `belongs_to`:

```elixir
defmodule MyApp.Event do
  use Ash.Resource, domain: MyApp.Domain, data_layer: AshPostgres.DataLayer

  postgres do
    table "events"
    repo MyApp.Repo
    create_table_options "PARTITION BY RANGE (id)"
  end

  attributes do
    uuid_v7_primary_key :id
    attribute :name, :string, public?: true
  end

  actions do
    defaults [:read, :destroy, create: [:name], update: [:name]]
  end
end
```

It has to be `uuid_v7_primary_key`. The random ids of `uuid_primary_key` usually fall outside the
partitions.

`create_table_options` is only used when the table is created. For a table that exists
already, see [Converting an existing table](converting-a-table.md).

## The migration

Run `mix ash.codegen add_events`, and create the first partitions in the migration it
writes, right after the table:

```elixir
create table(:events, primary_key: false, options: "PARTITION BY RANGE (id)") do
  add(:id, :uuid, null: false, default: fragment("uuidv7()"), primary_key: true)
  add(:name, :text)
end

execute(fn ->
  EctoPartition.maintain(repo(), [[table: "events", column: :id, interval: :month]])
end)
```

## The child spec

As in any other app, after the repo:

```elixir
children = [
  MyApp.Repo,
  {EctoPartition,
   repo: MyApp.Repo,
   tables: [[table: "events", column: :id, interval: :month, retention: {12, :month}]]}
]
```

## One table per tenant

With schema-based multitenancy (`strategy :context`) each tenant has its own copy of the
table, with its own partitions. In the tenant migration, add the schema to the name:

```elixir
logs = "#{prefix()}.logs"

execute(fn ->
  EctoPartition.maintain(repo(), [[table: logs, column: :id, interval: :month]])
end)
```

With `manage_tenant`, creating a tenant runs this migration, so its first partitions are
there right away.

The `:tables` of the child spec are fixed when it starts, so it doesn't see tenants
created later. Call `EctoPartition.maintain/3` from a scheduled job instead, for example
with Oban:

```elixir
defmodule MyApp.TenantPartitionWorker do
  use Oban.Worker, queue: :maintenance

  @impl Oban.Worker
  def perform(_job) do
    tables =
      for tenant <- MyApp.Repo.all_tenants() do
        [table: "#{tenant}.logs", column: :id, interval: :month, retention: {12, :month}]
      end

    EctoPartition.maintain(MyApp.Repo, tables)
    :ok
  end
end
```

It raises at the first tenant that fails, and the ones after it wait for a run that
succeeds. `mix ecto_partition.status --check` without table names looks at every tenant.

A tenant name can't contain a dot: `EctoPartition` reads what comes before the first dot as
the schema.

## What doesn't work

These are limits of Postgres, not of Ash:

- An `identity` has to include `id`, so it can't make another attribute unique in the
  table. See [Designing a partitioned table](designing_a_table.md#the-key).
- A `custom_indexes` entry with `concurrently: true` fails on a partitioned table.
