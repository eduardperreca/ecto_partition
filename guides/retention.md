# Retention and archiving

`:retention` says how long data is kept. A partition is removed when all its rows are
older than that.

```elixir
[table: "events", interval: :month, retention: {12, :month}]
```

It applies to every partition of the table, including those you created by hand.

## What happens to old partitions

| `:retention_action` | Effect |
| --- | --- |
| `:drop` (default) | The partition and its rows are gone |
| `:detach` | It becomes a normal table, which you drop when you like |
| `:detach_concurrently` | The same, without blocking queries. Postgres 14 or later |

`:drop` and `:detach` need an exclusive lock on the table for a moment. They wait for
running queries, and new ones wait behind them. After `:lock_timeout`, 5 seconds by
default, they give up and try again at the next run.

`:detach_concurrently` avoids that wait, with conditions of its own. The main ones:

- the table can't have a `DEFAULT` partition;
- it can't run inside a transaction;
- it needs a direct connection, or a pooler in session mode. Behind PgBouncer in
  transaction mode, use `:detach`.

The documentation of `EctoPartition` has the full list.

## Archive before dropping

`:before_drop` is called with the repo and the partition. This one writes the rows to a
CSV file:

```elixir
defmodule MyApp.PartitionArchive do
  alias Ecto.Adapters.SQL

  def save(repo, partition, dir) do
    path = Path.join(dir, partition.name <> ".csv")

    repo
    |> SQL.stream("COPY #{partition.name} TO STDOUT WITH (FORMAT csv, HEADER)")
    |> Stream.flat_map(& &1.rows)
    |> Stream.into(File.stream!(path))
    |> Stream.run()

    :ok
  end
end
```

```elixir
[
  table: "events",
  interval: :month,
  retention: {12, :month},
  before_drop: {MyApp.PartitionArchive, :save, ["/var/archive"]}
]
```

Three rules for the function:

- **Return `:ok` to go ahead.** With anything else the partition stays, an error is
  logged, and the next run tries again.
- **Make it safe to run twice.** If the drop fails after it, it runs again for the same
  partition. Write to the same file or object each time.
- **Mind the time.** It runs in the maintenance transaction, limited by the repo's
  `:timeout`. Pass a larger `:timeout` to archive large partitions.

## Fill gaps in the past

If your app was off for a while, or rows arrive late, `backfill: true` also creates the
missing partitions inside the retention window.
