# Running in production

## Several nodes

Every node can run `EctoPartition`. Each table is maintained under a Postgres advisory
lock, so two nodes never work on the same one at once, and the second finds nothing to
do.

## Know when it fails

A failed run is logged and tried again at the next one. Meanwhile inserts keep working,
because the partitions for the next periods exist already: with `premake: 3` and
`:month` you have three months to notice. Do notice, though:

```elixir
defmodule MyApp.PartitionAlerts do
  require Logger

  def attach do
    :telemetry.attach(
      "partition-alerts",
      [:ecto_partition, :maintain, :exception],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  def handle_event(_event, _measurements, meta, _config) do
    Logger.error("partition maintenance failed for #{meta.table}: #{inspect(meta.reason)}")
  end
end
```

Call `MyApp.PartitionAlerts.attach()` when your application starts. The other events are
in `EctoPartition.maintain/3`.

The events say nothing when maintenance isn't running at all, for example because the
child spec was removed. To catch that too, check the database itself, in a deploy step
or a cron job:

```console
$ mix ecto_partition.status events --check --premake 2
events (2 partitions, bounds in UTC)
  events_p2026_12  2026-12-01 00:00  2027-01-01 00:00  24 kB
  events_p2027_01  2027-01-01 00:00  2027-02-01 00:00  24 kB
events: 1 partition ready after the current one, expected 2
** (Mix) Some partitioned tables need attention
```

It exits with status 1 when a table has no partition for now, has fewer than `--premake`
ready after it, has rows in its `DEFAULT` partition, or has a partition left detach
pending. Pass a number below the `:premake` of your maintenance: when a period starts, one
partition is missing until the next run.

A release has no Mix. Call `EctoPartition.check/3` there, for example from a health check
endpoint. It returns the same messages in a list, empty when all is well.

To look at the partitions and the last run of each table, add
`EctoPartition.DashboardPage` to Phoenix LiveDashboard:

```elixir
live_dashboard "/dashboard", additional_pages: [partitions: EctoPartition.DashboardPage]
```

## With Oban

To run maintenance as a job, leave the child spec out and call `EctoPartition.maintain/3`:

```elixir
defmodule MyApp.PartitionWorker do
  use Oban.Worker, queue: :maintenance

  @impl Oban.Worker
  def perform(_job) do
    EctoPartition.maintain(MyApp.Repo, [
      [table: "events", interval: :month, premake: 2, retention: {3, :month}]
    ])

    :ok
  end
end
```

It raises on a database error, so Oban retries the job. Schedule it once a day with
Oban's cron plugin.

## Locks

Creating a partition doesn't block reads or writes on the table. Two things still take a
stronger lock for a moment: a `DEFAULT` partition, which Postgres locks and scans, and
tables that this one references with a foreign key, whose writes wait.

Removing a partition with `:drop` or `:detach` does lock the table. It happens after the
new partitions are committed, so if it has to give up, they are there anyway.

Maintenance waits at most `:lock_timeout`, 5 seconds by default, for a lock on the
table. Without that limit, one long report could hold maintenance back, and maintenance
would hold back everyone else.

If runs keep failing for this reason, look for the long transaction that is using the
table. For retention, `:detach_concurrently` lets queries go on: see
[Retention and archiving](retention.md).

## Rows without a partition

An insert fails when no partition covers its time:

```
ERROR: no partition of relation "events" found for row
```

Common causes are a date far in the past or in the future. Raise `:premake`, use
`:backfill`, or reject such dates in your code.

A `DEFAULT` partition would accept those rows, but it has a cost. Postgres scans it each
time a partition is created, and won't create one for a period that has rows in it. If
that happened, `EctoPartition.split_default/4` moves the rows of one period out:

```elixir
EctoPartition.split_default(MyApp.Repo, [table: "events", interval: :month], ~D[2027-01-01])
#=> 1520
```

It locks the table while it works, so run it when the table is quiet.

## In tests

Leave the process out of the supervision tree in the test environment. The migrations
create the first partitions, relative to the day they run. If your test database lives
for months, create the missing ones before the suite starts:

```elixir
# test/test_helper.exs, before Ecto.Adapters.SQL.Sandbox.mode/2
EctoPartition.maintain(MyApp.Repo, [[table: "events", interval: :month]])
```
