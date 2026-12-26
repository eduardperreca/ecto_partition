# EctoPartition

[![CI](https://github.com/eduardperreca/ecto_partition/actions/workflows/ci.yml/badge.svg)](https://github.com/eduardperreca/ecto_partition/actions/workflows/ci.yml)
[![Hex](https://img.shields.io/hexpm/v/ecto_partition.svg)](https://hex.pm/packages/ecto_partition)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/ecto_partition)

Tables like `events`, `logs` and `audit_rows` grow forever, and keeping them partitioned usually means a cron script that someone has to remember to fix. EctoPartition creates next month's partitions and drops last year's from inside your Ecto app, with no Postgres extension.

## Quick start

**1. Add the dependency** to `mix.exs`:

```elixir
{:ecto_partition, "~> 0.1"}
```

**2. Create a partitioned table** in a normal migration. The partition column has to be part of the primary key.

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

And `EctoPartition.list(MyApp.Repo, "events")` returned:

```elixir
[
  %{name: "events_p2026_09", from: ~U[2026-09-01 00:00:00.000000Z], to: ~U[2026-10-01 00:00:00.000000Z]},
  %{name: "events_p2026_10", from: ~U[2026-10-01 00:00:00.000000Z], to: ~U[2026-11-01 00:00:00.000000Z]},
  %{name: "events_p2026_11", from: ~U[2026-11-01 00:00:00.000000Z], to: ~U[2026-12-01 00:00:00.000000Z]},
  %{name: "events_p2026_12", from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z]},
  %{name: "events_p2027_01", from: ~U[2027-01-01 00:00:00.000000Z], to: ~U[2027-02-01 00:00:00.000000Z]},
  %{name: "events_p2027_02", from: ~U[2027-02-01 00:00:00.000000Z], to: ~U[2027-03-01 00:00:00.000000Z]}
]
```

The Ecto schema needs nothing special:

```elixir
schema "events" do
  field :name, :string
  timestamps(type: :utc_datetime_usec, updated_at: false)
end
```

## Options

Per table:

| Option | Default | |
|---|---|---|
| `table` | required | Parent table, optionally schema-qualified (`"audit.events"`). |
| `interval` | required | `:day`, `:week` (ISO weeks, Monday to Monday) or `:month`. |
| `column` | `nil` | If set, maintenance raises unless the table is `PARTITION BY RANGE (column)`. |
| `premake` | `3` | Periods to create after the current one. |
| `retention` | `nil` | `{n, :day \| :week \| :month}`. Partitions whose upper bound is older than `now - n` are removed. |
| `retention_action` | `:drop` | `:drop` or `:detach` (keeps the data as a standalone table). |

For the process: `repo`, `tables`, `every` (ms, default one hour), `lock_timeout` (ms, default 5000), `name`.

Partitions are named `events_p2026_12`, `events_p2026w52` and `events_p2026_12_26`. Bounds are UTC midnights and work for `timestamptz`, `timestamp` and `date` columns.

## Using Oban or another scheduler

Skip the child spec and call the function from a job:

```elixir
EctoPartition.maintain(MyApp.Repo, [
  [table: "events", interval: :month, premake: 2, retention: {3, :month}]
])
```

It returns what it did, e.g. `[%{table: "events", created: ["events_p2027_02"], dropped: ["events_p2026_08"]}]`, and raises on database errors.

## How it works

- Existing partitions and their bounds are read from the catalog (`pg_inherits` and `pg_get_expr(relpartbound)`), not from their names. Partitions you created by hand are left alone, and no partition is created over a range one of them already covers.
- Each table is maintained in its own transaction holding `pg_advisory_xact_lock`, so every node of your app can run it at the same time.
- `lock_timeout` is set inside that transaction, so maintenance gives up instead of queueing behind a long query and blocking everything else on the table. A failed run is logged and tried again on the next tick.

## Why not pg_partman?

pg_partman is the standard tool and does much more. But it is an extension: on managed Postgres it is only there if your provider offers it, in the version they ship, and it needs `pg_cron` or its background worker to run on a schedule. Its configuration lives in database tables, away from your code. EctoPartition needs no extension and no superuser, only the right to create tables. It runs plain SQL from your app, and its configuration sits next to your repo and goes through the same pull requests.

## Not supported yet

- Converting an existing, non-partitioned table.
- List and hash partitioning, sub-partitioning, intervals other than day, week and month.
- `DETACH PARTITION CONCURRENTLY` (detaching and dropping take a short `ACCESS EXCLUSIVE` lock on the parent).
- Telemetry events (only `Logger` for now).
- Filling gaps in the past: partitions are created from the current period forward.

## License

MIT
