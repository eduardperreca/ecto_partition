# Changelog

## 0.9.0 - 2026-12-30

Added

- `mix ecto_partition.status --check` exits with status 1 when a table needs attention: no partition for now, too few ready after it (`--premake`), rows in the `DEFAULT` partition, or a partition left detach pending. `EctoPartition.check/3` returns the same as a list, for releases.
- A guide for Ash, with schema-based multitenancy.

Fixed

- `mix ecto_partition.status` without table names failed when a table or schema name needs quotes.

## 0.8.0 - 2026-12-30

Added

- `mix ecto_partition.gen.convert` writes the two migrations of the conversion guide for an existing table, with its indexes, foreign keys, checks, sequences and grants. It stops and lists the reasons when something would not follow the table, such as triggers, views or foreign keys pointing to it.

## 0.7.0 - 2026-12-30

Changed

- New partitions are created as a plain table and added with `ATTACH PARTITION`, which doesn't block reads and writes on the table. `PARTITION OF` took an `ACCESS EXCLUSIVE` lock on it.
- Partitions are created and removed in separate transactions, so a `DROP` that runs out of `lock_timeout` no longer undoes the new partitions.

## 0.6.0 - 2026-12-30

Added

- Time intervals on a `uuid` partition column holding UUIDv7s (or ULIDs). The primary key can then be `id` alone, so other tables can reference it and a lookup by `id` reads one partition.
- `mix ecto_partition.gen.migration --type uuid`.
- CI runs on Postgres 18.

## 0.5.0 - 2026-12-28

Added

- `EctoPartition.DashboardPage`, a Phoenix LiveDashboard page: for each maintained table the partitions with bounds and row estimates, the last run, the next partition to be created and removed, and what the last run skipped. `phoenix_live_dashboard` is an optional dependency.
- `interval: :year` for tables with few rows, with partitions named `events_p2026`, and `retention: {n, :year}`.
- `mix ecto_partition.gen.migration --type` sets the type of the partition column: `utc_datetime_usec` (default), `utc_datetime`, `naive_datetime`, `naive_datetime_usec` or `date`.

Changed

- `mix ecto_partition.install` writes the child spec without brackets around the options.

## 0.4.2 - 2026-12-27

- Smaller package: Dialyzer files from development were included by mistake.

## 0.4.1 - 2026-12-27

- Guides for the common tasks, and a main page with the public API.

## 0.4.0 - 2026-12-27

Added

- `:timeout` option for `maintain/3`, `split_default/4` and the process: how long one maintenance transaction may hold its connection, for a `before_drop` that archives large partitions. Default: the repo's `:timeout`, as before.
- `retention_action: :detach_concurrently` detaches expired partitions with `DETACH PARTITION ... CONCURRENTLY` (Postgres 14 or later), so queries on the table are not blocked. A detach left pending by an interrupted run is finished with `FINALIZE` by a later run, whatever the `retention_action`; a failed `FINALIZE` only logs a warning. It raises on older Postgres, on tables with a `DEFAULT` partition and inside a transaction, and needs a direct or session-pooled connection.
- `EctoPartition.split_default/4` moves the rows of one period out of the `DEFAULT` partition into a new partition, in one transaction, and returns how many rows moved. It replaces the SQL in the README. It refuses tables that another table has a foreign key to, or that have triggers, because moving the rows would fire them.

Changed

- The warning for a period skipped because of rows in the `DEFAULT` partition points to `split_default`.

## 0.3.0 - 2026-12-26

Added

- `mix ecto_partition.gen.migration` writes the migration for a new partitioned table, including its first partitions.
- `before_drop` option: a function or `{mod, fun, args}` called before a partition is dropped or detached, for archiving. Anything but `:ok` keeps the partition.
- Integer range partitioning with `interval: {:integer, size}`, following the largest key.
- `mix ecto_partition.install` for `mix igniter.install ecto_partition`. Igniter is an optional dependency.
- A guide for converting an existing table, run by the test suite.
- A measured comparison of `DELETE` and dropping a partition in the README, with its script.
- CONTRIBUTING.md and issue templates.

Fixed

- Partitions bounded by `MINVALUE` or `MAXVALUE` were not seen as covering their range, so maintenance tried to create an overlapping partition and failed. `list/2` now returns their bounded side.

## 0.2.1 - 2026-12-26

Fixed

- A run that had to create or drop many partitions did it all in one transaction, which could exceed `max_locks_per_transaction` (for example `interval: :day` with `backfill` and a long retention). Changes are now made at most 10 per transaction, each transaction taking the advisory lock again.

## 0.2.0 - 2026-12-26

Added

- Telemetry: `[:ecto_partition, :maintain, :start | :stop | :exception]` for each table, with `:created`, `:dropped` and `:skipped` in the stop metadata.
- `backfill: true` creates missing past partitions inside the retention window.
- `mix ecto_partition.status` prints partitions with bounds and size.
- `list/2` entries have a `:default` key.
- Results have a `:skipped` list.

Fixed

- Periods with rows in the `DEFAULT` partition made the whole run for that table fail. They are now skipped with a warning.
- Partition names over 63 bytes were truncated by Postgres and could collide. They are shortened with a hash.
- The advisory lock was keyed on the table name as written, so `"events"` and `"public.events"` did not exclude each other. It is keyed on the oid.
- A `:now` outside UTC could pick the wrong current period.
- A table that is not range-partitioned now raises `ArgumentError` before doing anything.
- `lock_timeout` leaked into a surrounding transaction, such as a migration.
- A partition key that is an expression caused a syntax error.
- `created` names are now printed by Postgres, like `dropped` and `list/2`.
- In the process, one failing table stopped the tables after it.

## 0.1.0 - 2026-12-26

First release.

- `EctoPartition` process: runs maintenance at start and every `:every` milliseconds.
- `EctoPartition.maintain/3`: creates partitions from the current period through `:premake` periods ahead, and drops or detaches partitions older than `:retention`. One transaction per table, guarded by `pg_advisory_xact_lock`, with a `lock_timeout`.
- `EctoPartition.list/2`: partitions of a table with their bounds, read from the catalog.
- Intervals `:day`, `:week` (ISO weeks) and `:month`, on `timestamptz`, `timestamp` and `date` columns.
