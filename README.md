# EctoPartition

[![CI](https://github.com/eduardperreca/ecto_partition/actions/workflows/ci.yml/badge.svg)](https://github.com/eduardperreca/ecto_partition/actions/workflows/ci.yml)
[![Hex](https://img.shields.io/hexpm/v/ecto_partition.svg)](https://hex.pm/packages/ecto_partition)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/ecto_partition)

Tables like `events`, `logs` and `audit_rows` grow forever, and keeping them partitioned usually means a cron script that someone has to remember to fix. EctoPartition creates next month's partitions and drops last year's from inside your Ecto app, with no Postgres extension.

![Generating a table partitioned by month, then maintenance creating the next partitions and dropping an old one](https://raw.githubusercontent.com/eduardperreca/ecto_partition/main/assets/demo.gif)

## Quick start

**1. Add the dependency** to `mix.exs`:

```elixir
{:ecto_partition, "~> 0.9"}
```

With [Igniter](https://hexdocs.pm/igniter), `mix igniter.install ecto_partition` adds the dependency and the child spec from step 3 for you.

**2. Create a partitioned table** in a normal migration. Generate it with

```
mix ecto_partition.gen.migration events --column inserted_at --interval month
```

(add `--type` if the column is not a `utc_datetime_usec`) or write it yourself. The partition column has to be part of the primary key.

```elixir
defmodule MyApp.Repo.Migrations.CreateEvents do
  use Ecto.Migration

  def up do
    create table(:events, primary_key: false, options: "PARTITION BY RANGE (inserted_at)") do
      add :id, :bigserial, primary_key: true
      add :name, :string, null: false
      add :inserted_at, :utc_datetime_usec, primary_key: true
    end

    # Create the first partitions now, so inserts work before the app starts.
    flush()

    EctoPartition.maintain(repo(), [
      [table: "events", column: :inserted_at, interval: :month, premake: 2]
    ])
  end

  # Dropping the parent drops its partitions.
  def down, do: drop(table(:events))
end
```

**3. Add it to your supervision tree** in `application.ex`, after the repo:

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

That's it. On start and then every hour it makes sure the current month and the next two have partitions, and drops partitions whose data is all older than three months. On 2026-12-26 the log looked like this:

```
[info] ecto_partition: created events_p2027_02 [2027-02-01, 2027-03-01)
[info] ecto_partition: dropped events_p2026_08 (upper bound 2026-09-01 00:00:00.000000Z)
```

And `mix ecto_partition.status` printed:

```
events (6 partitions, bounds in UTC)
  events_p2026_09  2026-09-01 00:00  2026-10-01 00:00  3584 kB
  events_p2026_10  2026-10-01 00:00  2026-11-01 00:00  3696 kB
  events_p2026_11  2026-11-01 00:00  2026-12-01 00:00  3584 kB
  events_p2026_12  2026-12-01 00:00  2027-01-01 00:00  2416 kB
  events_p2027_01  2027-01-01 00:00  2027-02-01 00:00  16 kB
  events_p2027_02  2027-02-01 00:00  2027-03-01 00:00  16 kB
```

The Ecto schema needs nothing special:

```elixir
schema "events" do
  field :name, :string
  timestamps(type: :utc_datetime_usec, updated_at: false)
end
```

## Guides

- [Getting started](guides/getting_started.md)
- [Designing a partitioned table](guides/designing_a_table.md)
- [Retention and archiving](guides/retention.md)
- [Running in production](guides/production.md)
- [Converting an existing table](guides/converting-a-table.md)
- [Using it with Ash](guides/ash.md)

## Why partition

Removing old rows with `DELETE` is slow, writes a lot of WAL and does not give the space back. Dropping a partition is a catalog change. Removing one month of 1,000,000 rows (about 190 MB) from a 2,000,000-row table, on Postgres 17 in Docker on an Apple M1 laptop, two runs ([script](https://github.com/eduardperreca/ecto_partition/blob/main/bench/delete_vs_drop.sql)):

| | `DELETE ... WHERE inserted_at < ...` | `DROP TABLE events_p2026_11` |
|---|---|---|
| Time | 1.0 to 1.2 s, then `VACUUM` 0.9 to 3.6 s | 30 to 77 ms |
| WAL written | 196 MB | 68 to 82 kB |
| Table size after | 370 MB, same as before, also after `VACUUM` | 194 MB |
| Dead rows left | 1,000,000 | 0 |

On a production database the `DELETE` also competes with live queries, and every replica has to receive and replay that WAL.

## Options

Per table:

| Option | Default | |
|---|---|---|
| `table` | required | Parent table, optionally schema-qualified (`"audit.events"`). |
| `interval` | required | `:day`, `:week` (ISO weeks, Monday to Monday), `:month`, `:year`, or `{:integer, size}` for an integer key. See [Integer ranges](#integer-ranges). |
| `column` | `nil` | If set, maintenance raises unless the table is `PARTITION BY RANGE (column)`. |
| `premake` | `3` | Periods to create after the current one. |
| `retention` | `nil` | `{n, :day \| :week \| :month \| :year}`. Partitions whose upper bound is older than `now - n` are removed. |
| `retention_action` | `:drop` | `:drop`, `:detach` (keeps the data as a standalone table) or `:detach_concurrently`. See [Detaching without blocking](#detaching-without-blocking). |
| `before_drop` | `nil` | `fn repo, partition -> ... end` or `{mod, fun, args}`, called before a partition is dropped or detached. Return `:ok` to go ahead; anything else keeps it. See [Archiving](#archiving-before-dropping). |
| `backfill` | `false` | Also create missing partitions for past periods inside the retention window, for late rows or after an outage. Needs `retention`. |

For the process: `repo`, `tables`, `every` (ms, default one hour), `lock_timeout` (ms, default 5000, 0 for none), `timeout` (ms one transaction may take, default the repo's `:timeout`), `name`. To run two of them, give each an `id` with `Supervisor.child_spec/2`.

Partitions are named `events_p2026`, `events_p2026_12`, `events_p2026w52` and `events_p2026_12_26`. Names that would go over Postgres's 63-byte limit get a shortened table part and a hash. Bounds are UTC midnights, so a `:day` partition holds one UTC day. They work for `timestamptz`, `timestamp` (stored as UTC, as Ecto does) and `date` columns, for a key that is an expression on one of them, and for [UUIDv7 keys](#uuidv7-keys).

## UUIDv7 keys

Partitioning by `inserted_at` makes the primary key `(id, inserted_at)`. A UUIDv7 starts with the time it was made, so the table can be partitioned by `id` instead and keep `id` as its whole primary key. Other tables can reference it, and a lookup by `id` reads one partition:

```elixir
create table(:events, primary_key: false, options: "PARTITION BY RANGE (id)") do
  add :id, :uuid, primary_key: true
end

[table: "events", column: :id, interval: :month, retention: {12, :month}]
```

The ids have to be UUIDv7s, or ULIDs stored as `uuid`. See [the guide](guides/designing_a_table.md#uuidv7-keys) for the schema and for queries by time.

## Integer ranges

Tables keyed by a growing integer can be partitioned by it instead:

```elixir
[table: "events", column: :id, interval: {:integer, 1_000_000}, premake: 2]
```

This creates `events_p0` for ids 0 to 999999, `events_p1000000` and so on. The current range is the one holding the largest id (`SELECT max(id)`, fast with the primary key index), and `premake` ranges are kept ahead of it. Retention is time-based, so it is not available for integer ranges.

## Using Oban or another scheduler

Skip the child spec and call the function from a job:

```elixir
EctoPartition.maintain(MyApp.Repo, [
  [table: "events", interval: :month, premake: 2, retention: {3, :month}]
])
```

It returns what it did, e.g. `[%{table: "events", created: ["events_p2027_02"], dropped: ["events_p2026_08"], skipped: []}]`, and raises on database errors. `EctoPartition.list(repo, "events")` returns each partition as `%{name: "events_p2026_12", from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z], default: false}`.

## Archiving before dropping

`before_drop` runs inside the maintenance transaction, holding the table's lock, so it can stream the partition with `COPY`. This writes each partition to a CSV file before it is dropped:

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

[table: "events", interval: :month, retention: {12, :month},
 before_drop: {MyApp.PartitionArchive, :save, ["/var/archive"]}]
```

To upload to S3 instead, stream the same rows into your S3 client's multipart upload. If the hook returns anything but `:ok`, the partition is kept, an error is logged and the partition is listed under `skipped`; the next run tries again. If it raises, the run for that table fails and nothing in that batch is dropped. With `retention_action: :detach_concurrently` the hook runs in a transaction of its own, just before the detach. Either way it can run again for the same partition when the drop or detach after it fails, so make it idempotent: write to the same file or object key each time, as above, or upsert.

## Detaching without blocking

`:drop` and `:detach` take an `ACCESS EXCLUSIVE` lock on the parent table for a moment: they wait for running queries on the table, and new queries wait behind them. On Postgres 14 or later, `retention_action: :detach_concurrently` uses `DETACH PARTITION ... CONCURRENTLY` instead, which takes a `SHARE UPDATE EXCLUSIVE` lock and lets reads and writes go on:

```elixir
[table: "events", interval: :month, retention: {3, :month}, retention_action: :detach_concurrently]
```

Detached partitions stay in the database as plain tables; drop them when you no longer need them. The limits:

- It raises on Postgres 13 or older, and on a table with a `DEFAULT` partition, which Postgres does not allow.
- It can't run in a transaction, so `maintain/3` raises when called inside one, such as a migration, and there is something to detach.
- It runs after the partitions are created, one partition at a time, on a connection that holds the table's advisory lock at session level, so other nodes still wait for it. `timeout` applies to each partition.
- Because of that session lock, it needs a direct connection to Postgres or a session-pooling proxy. Behind PgBouncer in transaction mode (`pool_mode = transaction`) the lock, the unlock and the `lock_timeout` setting can land on different server connections: the lock stays held and maintenance of the table stops on every node. Use `:detach` there.
- It waits, up to `lock_timeout`, for every transaction that is using the table. If it runs out of time or is interrupted, Postgres leaves the partition "detach pending" (new queries no longer see it). A later run finishes it with `DETACH PARTITION ... FINALIZE`, after creating partitions and without calling `before_drop` again, also if you have switched to `:detach` or `:drop` since. Until then no other partition of the table is detached.
- `FINALIZE` waits, up to `lock_timeout`, for every older transaction in the database, such as a long report or `pg_dump`. If it runs out it logs a warning and the next run tries again. It can also deadlock with another node's maintenance waiting for the advisory lock; Postgres cancels one of the two after `deadlock_timeout`, and that one tries again on its next run.
- A pending partition that is not past the retention cutoff was detached by someone else: it is left alone with a warning, and you finish it yourself.

## Telemetry

Each table maintained is a `:telemetry.span/3`: `[:ecto_partition, :maintain, :start | :stop | :exception]`. Metadata has `:repo` and `:table`, and `:stop` adds `:created`, `:dropped` and `:skipped`. To alert when maintenance fails:

```elixir
defmodule MyApp.PartitionAlerts do
  require Logger

  def attach do
    :telemetry.attach("partition-alerts", [:ecto_partition, :maintain, :exception], &__MODULE__.handle_event/4, nil)
  end

  def handle_event(_event, _measurements, meta, _config) do
    Logger.error("partition maintenance failed for #{meta.table}: #{inspect(meta.reason)}")
  end
end
```

## LiveDashboard

If your app has [Phoenix LiveDashboard](https://hex.pm/packages/phoenix_live_dashboard), add a page to it in the router:

```elixir
live_dashboard "/dashboard", additional_pages: [partitions: EctoPartition.DashboardPage]
```

For each table of the running `EctoPartition` processes it shows the partitions with their bounds and estimated rows, the last run, the next partition to be created and the next to be removed, and the periods the last run skipped. Tables maintained only by calling `maintain/3`, for example from Oban, are not listed.

## DEFAULT partitions

If the table has a `DEFAULT` partition, Postgres will not create a partition for a range that has rows in it. EctoPartition checks first: it skips that period, logs a warning, lists it under `skipped` and carries on with the other periods and retention. To fix it, move that period's rows into a new partition:

```elixir
EctoPartition.split_default(MyApp.Repo, [table: "events", interval: :month], ~D[2027-01-01])
#=> 1520
```

It takes the same table options as `maintain/3`, names the partition the way maintenance would and returns how many rows moved. It runs in one transaction: it deletes the rows from the default partition into a temporary table, creates the partition and inserts them back. Creating the partition scans the whole default partition and holds an `ACCESS EXCLUSIVE` lock on the table until the transaction commits, so with a large default partition run it when the table is quiet. The whole transaction is bounded by the repo's `:timeout`; pass `timeout:` to raise it for a large default partition.

Moving rows is a `DELETE` and an `INSERT`, so it would fire foreign key actions and triggers: an `ON DELETE CASCADE` from another table would delete the rows that reference the moved ones. Postgres has no way around that without superuser, so `split_default` raises if another table has a foreign key to the table or the table has triggers. Move those rows by hand, or don't keep a `DEFAULT` partition.

Creating any partition while a `DEFAULT` partition exists makes Postgres scan the default partition, so keep it small or don't have one.

## How it works

- Existing partitions and their bounds are read from the catalog (`pg_inherits` and `pg_get_expr(relpartbound)`), not from their names. No partition is created over a range that one you made by hand already covers. Retention does apply to them: a partition whose upper bound is past the cutoff is removed, whoever made it.
- Each table is maintained in transactions holding `pg_advisory_xact_lock` on the table's oid, so every node of your app can run it at the same time. `:detach_concurrently` and `split_default/4` take the same lock.
- A transaction creates or drops at most 10 partitions, then commits and goes on in a new one. A first run that has to create hundreds of partitions (`interval: :day` with `backfill`) therefore does not hit `max_locks_per_transaction`. When `maintain/3` runs inside a migration, everything shares the migration's transaction, so keep the first partitions there few.
- A new partition is created as a plain table and added with `ATTACH PARTITION`, so reads and writes on the table go on. Removing partitions happens in later transactions.
- `lock_timeout` is set inside each transaction, so maintenance gives up instead of queueing behind a long query and blocking everything else on the table. A failed run is logged, emits a telemetry exception event and is tried again on the next tick. One failing table does not stop the others.
- Each transaction, waiting for another node and `before_drop` included, may hold its connection for the repo's `:timeout`, or for `timeout` if you pass it; raise it when `before_drop` archives large partitions. When it runs out the connection is closed, which frees the lock, and the run fails. A hook stuck in Elixir code rather than in a query stays stuck, so give it its own timeout.

## Converting an existing table

```
mix ecto_partition.gen.convert events --column inserted_at --interval month
```

writes two migrations for your table. The old table becomes the first partition, without copying rows. The switch locks the table for a moment that does not grow with it: about 50 ms with 500,000 rows on a laptop. If something is in the way, such as a foreign key pointing to the table or a view, it says what and writes nothing. [The guide](guides/converting-a-table.md) explains each step.

## Why not pg_partman?

pg_partman is the standard tool and does much more. But it is an extension: on managed Postgres it is only there if your provider offers it, in the version they ship, and it needs `pg_cron` or its background worker to run on a schedule. Its configuration lives in database tables, away from your code. EctoPartition needs no extension and no superuser, only the right to create tables. It runs plain SQL from your app, and its configuration sits next to your repo and goes through the same pull requests.

## Not supported yet

- List and hash partitioning, sub-partitioning, and time intervals other than day, week, month and year.
- Filling gaps in the past without `retention` (there is no window to fill).

## Contributing

See [CONTRIBUTING.md](https://github.com/eduardperreca/ecto_partition/blob/main/CONTRIBUTING.md). Issues labelled [good first issue](https://github.com/eduardperreca/ecto_partition/labels/good%20first%20issue) are small and described in detail.

## See also

Other Ecto libraries from the same author:

- [ecto_automigrate](https://github.com/eduardperreca/ecto_automigrate): generate Ecto migrations from changes to your schemas
- [ecto_api_keys](https://github.com/eduardperreca/ecto_api_keys): prefixed, hashed API keys with scopes, rotation and a Plug
- [nplusone](https://github.com/eduardperreca/nplusone): find N+1 queries per request, LiveView event, Oban job or test

## License

MIT
