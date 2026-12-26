# Changelog

## 0.1.0 - 2026-12-26

First release.

- `EctoPartition` process: runs maintenance at start and every `:every` milliseconds.
- `EctoPartition.maintain/3`: creates partitions from the current period through `:premake` periods ahead, and drops or detaches partitions older than `:retention`. One transaction per table, guarded by `pg_advisory_xact_lock`, with a `lock_timeout`.
- `EctoPartition.list/2`: partitions of a table with their bounds, read from the catalog.
- Intervals `:day`, `:week` (ISO weeks) and `:month`, on `timestamptz`, `timestamp` and `date` columns.
