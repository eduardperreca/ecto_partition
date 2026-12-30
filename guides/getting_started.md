# Getting started

This guide creates a table partitioned by month, and keeps it supplied with
partitions.

A partitioned table is one table for your code and several for Postgres, one for
each period. Removing old data then means dropping a partition, which takes
milliseconds, instead of deleting millions of rows.

## Install

```elixir
# mix.exs
{:ecto_partition, "~> 0.9"}
```

With [Igniter](https://hex.pm/packages/igniter), `mix igniter.install ecto_partition`
adds the dependency and the child spec of step 3.

## 1. Create the table

```sh
mix ecto_partition.gen.migration events --column inserted_at --interval month
```

Add your columns to the migration it writes, then run `mix ecto.migrate`. The
migration also creates the first partitions, so inserts work right away. The partition
column is a `utc_datetime_usec`; pass `--type date` or `--type naive_datetime`, for
example, if yours is not.

If the table already exists and has data, follow
[Converting an existing table](converting-a-table.md) instead.

## 2. Write the schema

It needs nothing special:

```elixir
defmodule MyApp.Event do
  use Ecto.Schema

  schema "events" do
    field :name, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
```

## 3. Keep partitions coming

Add `EctoPartition` to your supervision tree, after the repo:

```elixir
children = [
  MyApp.Repo,
  {EctoPartition,
   repo: MyApp.Repo,
   tables: [
     [table: "events", column: :inserted_at, interval: :month, premake: 2, retention: {3, :month}]
   ]}
]
```

At start, and then every hour, it creates the partitions for this month and the next
two, and drops those whose data is all older than three months.

> #### Retention deletes data {: .warning}
>
> Leave `:retention` out until you are sure of the period. To keep a copy of what is
> dropped, see [Retention and archiving](retention.md).

## 4. Look at the result

```console
$ mix ecto_partition.status
events (6 partitions, bounds in UTC)
  events_p2026_09  2026-09-01 00:00  2026-10-01 00:00  3584 kB
  events_p2026_10  2026-10-01 00:00  2026-11-01 00:00  3696 kB
  ...
```

## Next

- [Designing a partitioned table](designing_a_table.md)
- [Retention and archiving](retention.md)
- [Running in production](production.md)
