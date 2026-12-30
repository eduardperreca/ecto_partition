# Designing a partitioned table

Partitioning changes a few rules of Postgres. It is easier to know them before the
table has data.

## Is it worth it?

It helps when a table grows with time and old rows are removed: events, logs, audit
trails, webhook deliveries. It doesn't help a table that is large but whose rows are
all kept and read by id. There it only adds limits.

## The key

The partition column has to be part of the primary key, and of every unique index:

```elixir
create table(:events, primary_key: false, options: "PARTITION BY RANGE (inserted_at)") do
  add :id, :bigserial, primary_key: true
  add :inserted_at, :utc_datetime_usec, primary_key: true
  add :external_id, :string, null: false
end

create unique_index(:events, [:external_id, :inserted_at])
```

This index doesn't stop the same `external_id` from appearing twice with two different
times. If you need a value to be unique across the whole table, keep it in a separate
table that isn't partitioned.

An upsert has to name the same columns:
`conflict_target: [:external_id, :inserted_at]`.

## UUIDv7 keys

A UUIDv7 starts with the time it was made, in milliseconds. A table can be partitioned by
such an `id`, and then `id` alone is the primary key:

```elixir
create table(:events, primary_key: false, options: "PARTITION BY RANGE (id)") do
  add :id, :uuid, primary_key: true
  add :name, :string, null: false
end
```

`mix ecto_partition.gen.migration events --type uuid` writes this migration. In the
schema, ask Ecto for version 7:

```elixir
@primary_key {:id, Ecto.UUID, autogenerate: [version: 7]}
schema "events" do
  field :name, :string
end
```

The options are the usual ones: `[table: "events", column: :id, interval: :month]`.

- Every id has to be a UUIDv7, or a ULID stored as `uuid`. A random UUIDv4 usually falls
  outside every partition, and the insert fails. Retention trusts the time in the id, so
  don't use it if clients can choose their ids.
- Unique indexes on other columns still have to include `id`.
- To read a period, filter on `id`, not on `inserted_at`. The smallest id of a moment is
  its milliseconds followed by zeros:

```elixir
def first_id(datetime) do
  Ecto.UUID.cast!(<<DateTime.to_unix(datetime, :millisecond)::48, 0::80>>)
end

from e in Event, where: e.id >= ^first_id(~U[2026-12-01 00:00:00Z])
```

## Foreign keys

A partitioned table can reference others as usual. With a UUIDv7 key, others can
reference it too. With a time column, the foreign key needs both columns, because `id` alone isn't unique for
Postgres. Tables that others point to are often better left whole.

## Queries

Postgres skips the partitions that can't match, but only if the query says which
period it wants:

```elixir
# reads one or two partitions
from e in Event, where: e.name == "login" and e.inserted_at >= ago(7, "day")

# reads them all
from e in Event, where: e.name == "login"
```

With a time column, a lookup by `id` alone checks the index of every partition. With a dozen partitions
you won't notice. With hundreds, add the time to the query when you have it.

## The interval

| Interval | Good for |
| --- | --- |
| `:month` | Most tables. A year is 12 partitions |
| `:year` | Tables with few rows, kept for years |
| `:week` | Retention counted in weeks |
| `:day` | Very large tables, or a retention of a few days |
| `{:integer, size}` | Tables ordered by a growing id. No retention |

Data goes away one partition at a time, so with `:month` and a retention of 3 months
some rows live for almost 4. Aim for dozens of partitions rather than thousands: the
planner looks at each one.

Bounds are midnights in UTC.
