# Changelog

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
