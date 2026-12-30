# Converting an existing table

This turns an existing `events` table into a partitioned one without copying
rows and with only a few milliseconds of exclusive lock. The old table becomes
the first partition, holding everything before a split point; EctoPartition
creates the partitions after it.

```
mix ecto_partition.gen.convert events --column inserted_at --interval month
```

writes the two migrations below for your table, with its own indexes, foreign keys,
checks, sequences and grants. It reads them from the database it connects to, usually
your development one, so check that production has the same. Read the files, and try them
on a copy of production first. The rest of this guide explains what they do, for writing
them by hand.

It assumes a table made by a normal Ecto migration: a `bigserial` `id` primary
key and a `NOT NULL` `inserted_at`. Adjust names to your table.

Before you start:

- Pick the split point: the start of a period that has not begun yet, here
  `2027-01-01`. Every existing row must be before it, and the two migrations
  below must run before that moment, because from the first one on inserts at
  or after the split point are rejected. Run both in the same deploy.
- Foreign keys from other tables to `events.id` must be dropped first. A
  partitioned table can only have unique keys that include the partition
  column, so `id` alone cannot be referenced any more.

## 1. Prepare, without blocking writes

```elixir
defmodule MyApp.Repo.Migrations.PrepareEventsForPartitioning do
  use Ecto.Migration

  # CREATE INDEX CONCURRENTLY cannot run inside a transaction.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # The new primary key must include the partition column.
    execute "CREATE UNIQUE INDEX CONCURRENTLY events_id_inserted_at_index ON events (id, inserted_at)"

    # Lets ATTACH PARTITION skip scanning the table. NOT VALID is instant;
    # VALIDATE scans the table but does not block reads or writes.
    execute """
    ALTER TABLE events ADD CONSTRAINT events_before_split
      CHECK (inserted_at IS NOT NULL AND inserted_at < '2027-01-01 00:00:00+00') NOT VALID
    """

    execute "ALTER TABLE events VALIDATE CONSTRAINT events_before_split"
  end

  def down do
    execute "ALTER TABLE events DROP CONSTRAINT events_before_split"
    execute "DROP INDEX events_id_inserted_at_index"
  end
end
```

## 2. Switch, in one short transaction

```elixir
defmodule MyApp.Repo.Migrations.PartitionEvents do
  use Ecto.Migration

  def up do
    # Fail fast instead of queueing behind a long query on events.
    execute "SET LOCAL lock_timeout = '5s'"

    execute "ALTER TABLE events RENAME TO events_old"
    execute "ALTER TABLE events_old DROP CONSTRAINT events_pkey"

    execute """
    ALTER TABLE events_old ADD CONSTRAINT events_old_pkey
      PRIMARY KEY USING INDEX events_id_inserted_at_index
    """

    execute "CREATE TABLE events (LIKE events_old INCLUDING DEFAULTS) PARTITION BY RANGE (inserted_at)"
    execute "ALTER TABLE events ADD PRIMARY KEY (id, inserted_at)"

    # The sequence belonged to events_old.id. Without this, dropping
    # events_old later would fail, or take the sequence with it.
    execute "ALTER SEQUENCE events_id_seq OWNED BY events.id"

    execute """
    ALTER TABLE events ATTACH PARTITION events_old
      FOR VALUES FROM (MINVALUE) TO ('2027-01-01 00:00:00+00')
    """

    execute "ALTER TABLE events_old DROP CONSTRAINT events_before_split"

    # Recreate each other index on the parent, under its old name. Postgres
    # reuses the matching index on events_old instead of building a new one.
    execute "ALTER INDEX events_inserted_at_index RENAME TO events_old_inserted_at_index"
    execute "CREATE INDEX events_inserted_at_index ON events (inserted_at)"

    flush()

    EctoPartition.maintain(repo(), [
      [table: "events", column: :inserted_at, interval: :month, premake: 3]
    ])
  end
end
```

On a local table with 300,000 rows the statements of the switch took about
4 ms in total, because nothing is copied or scanned. The guide's code is run
by the test suite.

## Afterwards

`events_old` is a partition from `MINVALUE` to the split point. With
`retention` set, it is dropped as one partition once the cutoff passes the
split point, which removes all the old rows at once. Use `before_drop` to
archive it, or `retention_action: :detach` to keep it as a plain table.
