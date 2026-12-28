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

## Foreign keys

A partitioned table can reference others as usual. For another table to reference
*it*, the foreign key needs both columns, because `id` alone isn't unique for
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

A lookup by `id` alone checks the index of every partition. With a dozen partitions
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
