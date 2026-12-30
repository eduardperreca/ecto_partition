defmodule EctoPartition do
  @moduledoc """
  Keeps time-range partitioned Postgres tables supplied with partitions.

  Add it to your supervision tree:

      {EctoPartition,
       repo: MyApp.Repo,
       tables: [
         [table: "events", column: :inserted_at, interval: :month, premake: 3, retention: {12, :month}]
       ],
       every: :timer.hours(1)}

  It runs `maintain/3` once at start and then every `:every` milliseconds.
  Errors are logged and the next run is attempted on schedule.

  Or call `maintain/3` yourself, for example from an Oban cron job.

  New here? Start with [Getting started](getting_started.md).

  ## Public API

    * `maintain/3` - create and remove partitions now
    * `list/2` - the partitions of a table, with their bounds
    * `check/3` - what needs attention in a table, for deploys and alerts
    * `split_default/4` - move rows out of a `DEFAULT` partition
    * `mix ecto_partition.gen.migration` - generate a partitioned table
    * `mix ecto_partition.gen.convert` - generate the migrations that partition
      an existing table
    * `mix ecto_partition.status` - print partitions and sizes
    * `EctoPartition.DashboardPage` - a Phoenix LiveDashboard page

  ## Table options

    * `:table` - the partitioned parent table, optionally schema-qualified
      (`"audit.events"`). Required.
    * `:interval` - `:day`, `:week` (ISO weeks, starting Monday), `:month` or
      `:year` for time columns, or `{:integer, size}` for an integer column such as
      `id`. Integer ranges are `size` wide and start at multiples of it; the
      current range is the one holding the largest key, and `:premake` ranges
      are created after it. Integer ranges take no `:retention`. Required.
    * `:column` - the partition key column. Optional. When given, maintenance
      raises if the table is not `PARTITION BY RANGE (column)`.
      It can be a `uuid` column holding UUIDv7s (or ULIDs), which start with
      their creation time: see [Designing a partitioned table](designing_a_table.md#uuidv7-keys).
    * `:premake` - how many periods after the current one to create. Default `3`.
    * `:retention` - `{n, :day | :week | :month | :year}`. Partitions whose upper bound
      is older than `now - n units` are removed. Default `nil` (keep everything).
    * `:retention_action` - `:drop` (default), `:detach` or
      `:detach_concurrently`. Detached partitions stay in the database as
      normal tables. `:detach_concurrently` uses
      `DETACH PARTITION ... CONCURRENTLY`, which does not block queries on
      the table. It needs Postgres 14 or later and a table without a
      `DEFAULT` partition, and raises otherwise. It runs after the other
      changes, outside a transaction, holding the advisory lock at session
      level, and raises if called inside a transaction with partitions to
      detach. If it is interrupted, the partition is left "detach pending" and
      a later run finishes it with `DETACH PARTITION ... FINALIZE`; until
      then no other partition of the table is detached. It needs
      a direct connection or session pooling: behind a proxy in transaction
      pooling mode (PgBouncer's `pool_mode = transaction`) the session lock
      and setting can land on another server connection and stay there,
      blocking maintenance of the table.
    * `:before_drop` - called as `fun.(repo, partition)` or
      `apply(mod, fun, [repo, partition | args])` before a partition is
      dropped or detached, inside the maintenance transaction (with
      `:detach_concurrently`, in a transaction of its own just before the
      detach, and not again for a pending detach). Return `:ok` to go ahead.
      Anything else keeps the partition, logs an error and lists it under
      `skipped`. Use it to archive the rows first. If the hook
      raises, or a query in it fails, the run for that table fails. It can
      run again for the same partition if the drop or detach after it fails
      (with `:detach_concurrently` the hook's transaction commits first), so
      make it idempotent: upsert, or overwrite the same file or object key.
    * `:backfill` - when `true`, also create missing partitions for past
      periods inside the retention window, for rows that arrive late or after
      an outage. Needs `:retention`. Default `false`.

  ## Process options

    * `:repo`, `:tables` - required.
    * `:every` - milliseconds between runs. Default one hour.
    * `:lock_timeout`, `:timeout` - see `maintain/3`.
    * `:name` - optional process name.

  All bounds are UTC midnights. Existing partitions are read from the catalog,
  so partitions you created by hand are respected as long as they do not
  overlap the ones this library would create.
  """

  use GenServer
  require Logger

  @intervals [:day, :week, :month, :year]

  # Process dictionary key for what the dashboard page shows.
  @status {__MODULE__, :status}

  @typedoc """
  A partition. `:from` is included and `:to` is not. They are `DateTime`s, or integers
  for integer ranges.
  """
  @type partition :: %{
          name: String.t(),
          from: DateTime.t() | integer() | nil,
          to: DateTime.t() | integer() | nil,
          default: boolean()
        }

  @typedoc "What `maintain/3` did to one table. The lists hold partition names."
  @type result :: %{
          table: String.t(),
          created: [String.t()],
          dropped: [String.t()],
          skipped: [String.t()]
        }

  @doc """
  Runs maintenance for each table, in transactions of its own.

  Each transaction takes `pg_advisory_xact_lock` on the table, so it is safe
  to run from several nodes at once. A transaction creates or drops at most
  10 partitions; when there is more to do, for example on a first run with
  `backfill`, it commits and continues in a new one, so it stays within
  `max_locks_per_transaction`. Inside a surrounding transaction (a migration)
  everything runs in that transaction. Returns what was done:

      [%{table: "events", created: ["events_p2027_03"], dropped: ["events_p2025_11"], skipped: []}]

  With `retention_action: :detach` or `:detach_concurrently`, `dropped` lists
  the detached partitions.
  `skipped` lists partitions that could not be created because the table's
  `DEFAULT` partition has rows in their range (a warning is logged), and
  partitions kept because `:before_drop` did not return `:ok`.

  Raises `ArgumentError` on bad options and `Postgrex.Error` on database errors.

  ## Telemetry

  Each table emits a `:telemetry.span/3` under `[:ecto_partition, :maintain]`:

    * `[:ecto_partition, :maintain, :start]` with metadata `%{repo: repo, table: table}`
    * `[:ecto_partition, :maintain, :stop]` with `:duration` and metadata that
      adds `:created`, `:dropped` and `:skipped`
    * `[:ecto_partition, :maintain, :exception]` with `:kind`, `:reason` and
      `:stacktrace` in metadata

  ## Options

    * `:now` - the time to compute periods from. Default `DateTime.utc_now()`.
    * `:lock_timeout` - milliseconds to wait for table locks while creating or
      dropping partitions. Default `5000`. `0` means no limit. This keeps a long-running query on
      the table from making maintenance queue up and block other queries.
    * `:timeout` - milliseconds one maintenance transaction may hold its
      connection, waiting for another node and `:before_drop` included, or
      the `:detach_concurrently` of one partition. Default: the repo's
      `:timeout`.
      Raise it for a `:before_drop` that archives large partitions. When it
      runs out, the connection is closed, which ends the transaction and
      frees the advisory lock, and the run raises. A hook stuck in Elixir
      code (not in a query) keeps its process stuck: give it its own
      timeout.
  """
  @spec maintain(Ecto.Repo.t(), [keyword()], keyword()) :: [result()]
  def maintain(repo, tables, opts \\ []) do
    # :batch_size is internal, for tests.
    opts = Keyword.validate!(opts, [:timeout, now: nil, lock_timeout: 5_000, batch_size: 10])
    now = DateTime.shift_zone!(opts[:now] || DateTime.utc_now(), "Etc/UTC")

    check!(
      is_integer(opts[:lock_timeout]) and opts[:lock_timeout] >= 0,
      ":lock_timeout must be a non-negative integer"
    )

    tables = Enum.map(tables, &normalize!/1)
    Enum.map(tables, &maintain_table(repo, &1, now, opts))
  end

  @doc """
  Lists the partitions of `table`, ordered by lower bound.

      [%{name: "events_p2026_12", from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z]}]

  `name` is the partition as Postgres prints it: quoted if needed and
  schema-qualified if it is not on the search path. `from` and `to` are `nil`
  for a `DEFAULT` partition (which also has `default: true`) and for
  `MINVALUE`/`MAXVALUE` bounds.
  """
  @spec list(Ecto.Repo.t(), String.t() | atom()) :: [partition()]
  def list(repo, table) do
    # Integer bounds are digits. A UUID holds Unix milliseconds in its first 48 bits; all ones is the
    # largest UUID, so no bound. The time literal has an offset only for timestamptz columns. Everything
    # else (timestamp, date) is read as UTC, which is how we write it.
    sql = ~S"""
    WITH p AS (
      SELECT c.oid::regclass::text AS name,
             pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT' AS def,
             regexp_match(pg_get_expr(c.relpartbound, c.oid),
                          'FROM \((?:''([^'']+)''|MINVALUE)\) TO \((?:''([^'']+)''|MAXVALUE)\)') AS b
      FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
      WHERE i.inhparent = $1::text::regclass
    )
    SELECT name,
           CASE WHEN b[1] ~ '^(-?\d+$|ffffffff-ffff-)' THEN NULL
                WHEN b[1] ~ '^[0-9a-f]{8}-' THEN
                  to_timestamp(('x0000' || replace(left(b[1], 13), '-', ''))::bit(64)::bigint / 1000.0)
                WHEN b[1] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[1]::timestamptz
                ELSE b[1]::timestamp AT TIME ZONE 'UTC' END,
           CASE WHEN b[2] ~ '^(-?\d+$|ffffffff-ffff-)' THEN NULL
                WHEN b[2] ~ '^[0-9a-f]{8}-' THEN
                  to_timestamp(('x0000' || replace(left(b[2], 13), '-', ''))::bit(64)::bigint / 1000.0)
                WHEN b[2] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[2]::timestamptz
                ELSE b[2]::timestamp AT TIME ZONE 'UTC' END,
           CASE WHEN b[1] ~ '^-?\d+$' THEN b[1]::bigint END,
           CASE WHEN b[2] ~ '^-?\d+$' THEN b[2]::bigint END,
           def
    FROM p ORDER BY 2 NULLS FIRST, 4 NULLS FIRST, 1
    """

    for [name, from, to, int_from, int_to, default] <-
          repo.query!(sql, [quote_name(to_string(table))]).rows do
      %{name: name, from: from || int_from, to: to || int_to, default: default}
    end
  end

  @doc """
  Returns what needs attention in `table`, as messages. An empty list means it is healthy.

      EctoPartition.check(MyApp.Repo, "events", premake: 2)
      #=> ["1 partition ready after the current one, expected 2"]

  It reports:

    * no partition for the current time, or for the largest key in integer ranges
    * fewer partitions than `:premake` after that one, without gaps
    * rows in the `DEFAULT` partition
    * a partition left detach pending

  It only reads the database, so it also notices that maintenance isn't
  running at all, which the telemetry events can't tell you.
  `mix ecto_partition.status --check` does the same from the command line.

  Raises `ArgumentError` if the table is not partitioned by a range of one column.

  ## Options

    * `:premake` - how many partitions must be ready after the current one.
      Default `1`. Keep it below the `:premake` of your maintenance: when a
      period starts, one is missing until the next run.
    * `:now` - the current time. Default `DateTime.utc_now()`.
  """
  @spec check(Ecto.Repo.t(), String.t() | atom(), keyword()) :: [String.t()]
  def check(repo, table, opts \\ []) do
    opts = Keyword.validate!(opts, now: nil, premake: 1)
    premake = opts[:premake]
    check!(is_integer(premake) and premake >= 0, ":premake must be a non-negative integer")

    t = %{table: to_string(table), column: nil, interval: nil}
    key = partition_key!(repo, t)
    check!(key.columns == 1, "#{t.table} is partitioned by more than one column")

    pending = pending(repo, t)
    {defaults, partitions} = repo |> list(t.table) |> Enum.split_with(& &1.default)
    # Inserts don't reach a partition that is detach pending.
    partitions = Enum.reject(partitions, &(&1.name in pending))

    check_ready(partitions, position(repo, t, key, partitions, opts[:now]), premake) ++
      for(
        %{name: name} <- defaults,
        %{rows: [[true]]} <- [repo.query!("SELECT EXISTS (SELECT 1 FROM #{name})")],
        do: "default partition #{name} has rows"
      ) ++
      for(name <- pending, do: "#{name} is detach pending")
  end

  # Where new rows go: the largest key in integer ranges, or the current time.
  defp position(repo, t, key, partitions, now) do
    if Enum.any?(partitions, &(is_integer(&1.from) or is_integer(&1.to))) do
      %{rows: [[max]]} = repo.query!("SELECT max(#{key.expr}) FROM #{quote_name(t.table)}")
      max || 0
    else
      now || DateTime.utc_now()
    end
  end

  defp check_ready(partitions, position, premake) do
    current =
      Enum.find(partitions, fn p ->
        (p.from == nil or not before?(position, p.from)) and
          (p.to == nil or before?(position, p.to))
      end)

    ready = if current, do: ready_after(partitions, current, premake)

    cond do
      current == nil -> ["no partition for #{position}"]
      ready < premake -> ["#{count(ready)} ready after the current one, expected #{premake}"]
      true -> []
    end
  end

  # Counts up to `max` partitions that follow each other without a gap.
  defp ready_after(_partitions, _current, 0), do: 0
  defp ready_after(_partitions, %{to: nil}, max), do: max

  defp ready_after(partitions, %{to: to}, max) do
    case Enum.find(partitions, &(&1.from == to)) do
      nil -> 0
      p -> 1 + ready_after(partitions, p, max - 1)
    end
  end

  defp count(1), do: "1 partition"
  defp count(n), do: "#{n} partitions"

  @doc """
  Moves the rows of one period out of the table's `DEFAULT` partition into a
  new partition for that period, in one transaction, and returns how many
  rows moved.

      EctoPartition.split_default(MyApp.Repo, [table: "events", interval: :month], ~D[2027-01-01])
      #=> 1520

  `table` takes the same options as in `maintain/3`; the partition gets the
  name and bounds maintenance would give it. `period` is any date in the
  period, or any key in the range for `{:integer, size}`.

  It deletes the period's rows from the default partition into a temporary
  table, creates the partition and inserts them back. Creating the partition
  scans the whole default partition and holds an `ACCESS EXCLUSIVE` lock on
  the table and the default partition until commit, so other queries on the
  table wait while the rows are inserted back. If rows for the period arrive
  in the default partition while it runs, it fails and changes nothing.

  Raises `ArgumentError` if the table has no `DEFAULT` partition, already
  has a partition overlapping the period, or is referenced by a foreign key
  or has triggers. Moving rows is a `DELETE` and an `INSERT`, which would
  fire them: an `ON DELETE CASCADE` would delete the referencing rows.

  ## Options

    * `:lock_timeout` - as in `maintain/3`. Default `5000`.
    * `:timeout` - milliseconds the whole transaction may take. Default: the
      repo's `:timeout`. Raise it for a large default partition.
  """
  @spec split_default(Ecto.Repo.t(), keyword(), Date.t() | integer(), keyword()) ::
          non_neg_integer()
  def split_default(repo, table, period, opts \\ []) do
    opts = Keyword.validate!(opts, [:timeout, lock_timeout: 5_000])
    t = normalize!(table)

    check!(
      if(match?({:integer, _}, t.interval),
        do: is_integer(period),
        else: is_struct(period, Date)
      ),
      "period must be a Date, or an integer for {:integer, size}"
    )

    from = period_start(period, t.interval)
    to = next(from, t.interval)
    name = partition_name(t.table, suffix(from, t.interval))
    parent = quote_name(t.table)

    {:ok, moved} =
      repo.transaction(
        fn ->
          lock!(repo, t, "pg_advisory_xact_lock")
          key = partition_key!(repo, t)
          existing = list(repo, t.table)
          default = Enum.find(existing, & &1.default)
          check!(default != nil, "#{t.table} has no DEFAULT partition")

          check!(
            not Enum.any?(existing, &overlaps?(&1, bound(from), bound(to))),
            "#{t.table} already has a partition overlapping [#{from}, #{to})"
          )

          # Moving rows is a DELETE and an INSERT, so it fires foreign key
          # actions and triggers, also on the default partition itself: an
          # ON DELETE CASCADE would delete the referencing rows. Postgres has
          # no way to move rows without that short of superuser, so refuse.
          %{rows: [[fires]]} =
            repo.query!(
              """
              SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND confrelid IN ($1::text::regclass, $2::text::regclass))
                  OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid IN ($1::text::regclass, $2::text::regclass) AND NOT tgisinternal)
              """,
              [parent, default.name]
            )

          check!(
            not fires,
            "split_default does not work on #{t.table}: it is referenced by a foreign key " <>
              "or has triggers, which moving its rows would fire"
          )

          # Generated columns can't be inserted into, Postgres computes them again.
          %{rows: [[columns]]} =
            repo.query!(
              "SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) FROM pg_attribute " <>
                "WHERE attrelid = $1::text::regclass AND attnum > 0 AND NOT attisdropped AND attgenerated = ''",
              [parent]
            )

          with_lock_timeout(repo, opts[:lock_timeout], fn ->
            %{num_rows: moved} =
              repo.query!("""
              CREATE TEMP TABLE ecto_partition_moving AS
              WITH moved AS (DELETE FROM #{parent} WHERE #{range(key, from, to)} RETURNING #{columns})
              SELECT * FROM moved
              """)

            repo.query!("""
            CREATE TABLE #{quote_name(name)} PARTITION OF #{parent}
            FOR VALUES FROM (#{literal(from, key)}) TO (#{literal(to, key)})
            """)

            repo.query!(
              "INSERT INTO #{parent} (#{columns}) OVERRIDING SYSTEM VALUE SELECT * FROM ecto_partition_moving"
            )

            repo.query!("DROP TABLE ecto_partition_moving")

            Logger.info(
              "ecto_partition: moved #{moved} rows from the default partition to #{name}"
            )

            moved
          end)
        end,
        Keyword.take(opts, [:timeout])
      )

    moved
  end

  @doc false
  # For DashboardPage: the tables of every EctoPartition process on this node.
  # The processes keep their status in their dictionary, which can be read
  # while they are busy with a long run.
  # ponytail: scans all processes, register them if that gets slow.
  def overview(now \\ DateTime.utc_now()) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        {_key, status} <- [List.keyfind(dictionary, @status, 0)],
        table <- status.tables do
      t = normalize!(table)
      run = status.runs[table]

      Map.merge(
        %{repo: status.repo, table: t.table, last_run: run},
        describe(status.repo, t, run, now)
      )
    end
  end

  defp describe(repo, t, run, now) do
    key = partition_key!(repo, t)
    partitions = list(repo, t.table)
    {first, last} = first_and_last(repo, t, key, now)
    skipped = if run, do: run.skipped, else: []

    %{
      error: nil,
      partitions: put_rows(repo, partitions),
      next_created: next_created(t, partitions, skipped, first, last),
      next_removed: next_removed(t, partitions, now)
    }
  rescue
    # One broken table does not hide the others.
    e -> %{error: Exception.message(e), partitions: [], next_created: nil, next_removed: nil}
  end

  # The planner's estimate: -1 if never analyzed (0 before Postgres 14).
  defp put_rows(repo, partitions) do
    %{rows: rows} =
      repo.query!(
        "SELECT c.reltuples::bigint FROM unnest($1::text[]) WITH ORDINALITY AS u(n, i) " <>
          "JOIN pg_class c ON c.oid = n::regclass ORDER BY i",
        [Enum.map(partitions, & &1.name)]
      )

    Enum.zip_with(partitions, rows, fn p, [rows] -> Map.put(p, :rows, rows) end)
  end

  # The first period without a partition, and when maintenance creates it:
  # :now for the next run, or the date or key that brings it within :premake.
  # ponytail: walks one period at a time over what already exists.
  defp next_created(t, partitions, skipped, from, last) do
    to = next(from, t.interval)
    name = partition_name(t.table, suffix(from, t.interval))
    covering = Enum.filter(partitions, &overlaps?(&1, bound(from), bound(to)))

    cond do
      # Covered up to MAXVALUE.
      Enum.any?(covering, &(&1.to == nil)) -> nil
      covering != [] or name in skipped -> next_created(t, partitions, skipped, to, last)
      not before?(bound(last), bound(from)) -> {name, :now}
      true -> {name, premake_start(from, t)}
    end
  end

  defp premake_start(from, %{interval: {:integer, size}} = t), do: from - t.premake * size
  defp premake_start(from, t), do: Date.shift(from, [{t.interval, -t.premake}])

  defp next_removed(%{retention: nil}, _partitions, _now), do: nil

  defp next_removed(t, partitions, now) do
    bounded = Enum.filter(partitions, &is_struct(&1.to, DateTime))
    p = Enum.min_by(bounded, & &1.to, DateTime, fn -> nil end)

    cond do
      p == nil -> nil
      expired(t, [p], now) != [] -> {p.name, :now}
      true -> {p.name, expiry(t, p)}
    end
  end

  # The first day on which the partition is expired. Shifting by months and back
  # does not always give the same day (August 31 plus 6 months), so it is searched.
  defp expiry(%{retention: {n, unit}} = t, p) do
    p.to
    |> DateTime.shift([{unit, n}])
    |> Stream.iterate(&DateTime.shift(&1, day: 1))
    |> Enum.find(&(expired(t, [p], &1) != []))
    |> DateTime.to_date()
  end

  @doc false
  def format_bound(%{default: true}, :from), do: "DEFAULT"
  def format_bound(%{default: true}, :to), do: ""

  def format_bound(p, key) do
    case Map.fetch!(p, key) do
      nil -> "unbounded"
      int when is_integer(int) -> Integer.to_string(int)
      datetime -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M")
    end
  end

  defp maintain_table(repo, t, now, opts) do
    meta = %{repo: repo, table: t.table}
    acc = %{table: t.table, created: [], dropped: [], skipped: []}

    :telemetry.span([:ecto_partition, :maintain], meta, fn ->
      result = run_batches(repo, t, now, opts, acc)
      finished = finish_pending(repo, t, now, opts)
      {dropped, kept} = detach_concurrently(repo, t, now, opts)

      result = %{
        result
        | dropped: result.dropped ++ finished ++ dropped,
          skipped: result.skipped ++ kept
      }

      {result, Map.merge(meta, Map.take(result, [:created, :dropped, :skipped]))}
    end)
  end

  # Each transaction makes at most :batch_size changes. Every new or dropped
  # partition holds locks until commit, so doing hundreds at once (a first
  # run with backfill on a daily table) could run out of lock table space
  # (max_locks_per_transaction). Batches repeat until one has nothing to
  # create and room to spare.
  defp run_batches(repo, t, now, opts, acc) do
    batch = run_transaction(repo, t, now, opts, acc.skipped)

    acc = %{
      acc
      | created: acc.created ++ batch.created,
        dropped: acc.dropped ++ batch.dropped,
        skipped: acc.skipped ++ batch.skipped
    }

    if batch.created == [] and length(batch.dropped) + length(batch.kept) < opts[:batch_size],
      do: acc,
      else: run_batches(repo, t, now, opts, acc)
  end

  # :timeout (or the repo's) bounds the whole transaction, waiting for another
  # node and before_drop included; :lock_timeout bounds the table locks.
  defp run_transaction(repo, t, now, opts, skipped_before) do
    {:ok, result} =
      repo.transaction(
        fn ->
          lock!(repo, t, "pg_advisory_xact_lock")
          key = partition_key!(repo, t)

          with_lock_timeout(repo, opts[:lock_timeout], fn ->
            run_batch(repo, t, key, now, opts[:batch_size], skipped_before)
          end)
        end,
        Keyword.take(opts, [:timeout])
      )

    result
  end

  # Removing a partition locks the table, creating one doesn't. In separate
  # transactions, a removal that has to give up does not undo the new
  # partitions.
  defp run_batch(repo, t, key, now, budget, skipped_before) do
    existing = list(repo, t.table)
    {created, skipped} = create_missing(repo, t, key, existing, now, budget, skipped_before)

    {dropped, kept} =
      if created == [],
        do: expire(repo, t, existing, now, budget, skipped_before),
        else: {[], []}

    %{created: created, dropped: dropped, skipped: skipped ++ kept, kept: kept}
  end

  # Keyed on the table's oid, so "events" and "public.events" share a lock.
  # This also raises early if the table does not exist. Transaction-level and
  # session-level locks on the same key exclude each other.
  defp lock!(repo, t, fun) do
    repo.query!(
      "SELECT #{fun}(hashtext('ecto_partition'), $1::text::regclass::oid::int)",
      [quote_name(t.table)]
    )
  end

  # Set inside the transaction, and restored after so a surrounding
  # transaction (such as a migration) keeps its own setting. lock_timeout also
  # bounds waiting for an advisory lock.
  defp with_lock_timeout(repo, ms, fun) do
    %{rows: [[old]]} = repo.query!("SHOW lock_timeout")
    repo.query!("SELECT set_config('lock_timeout', $1, true)", ["#{ms}ms"])
    result = fun.()
    repo.query!("SELECT set_config('lock_timeout', $1, true)", [old])
    result
  end

  # Returns the partition key expression, e.g. "inserted_at", whether it is a
  # uuid column, whose bounds are written as UUIDs, and the number of columns.
  defp partition_key!(repo, t) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT pg_get_partkeydef(partrelid), coalesce(atttypid = 'uuid'::regtype, false), partnatts
        FROM pg_partitioned_table
        LEFT JOIN pg_attribute ON attrelid = partrelid AND attnum = partattrs[0]
        WHERE partrelid = $1::text::regclass
        """,
        [quote_name(t.table)]
      )

    case rows do
      [["RANGE (" <> rest, uuid, columns]] ->
        # Only the last ")": an expression key ends in "))".
        key = binary_part(rest, 0, byte_size(rest) - 1)

        if t.column && key != to_string(t.column) do
          raise ArgumentError,
                "ecto_partition: #{t.table} is partitioned by RANGE (#{key}), expected RANGE (#{t.column})"
        end

        check!(
          not uuid or not match?({:integer, _}, t.interval),
          "#{t.table} is partitioned by a uuid, which needs a time :interval"
        )

        %{expr: key, uuid: uuid, columns: columns}

      _ ->
        raise ArgumentError, "ecto_partition: #{t.table} is not a range-partitioned table"
    end
  end

  defp create_missing(repo, t, key, existing, now, budget, skipped_before) do
    {first, last} = first_and_last(repo, t, key, now)
    default = Enum.find(existing, & &1.default)

    periods =
      for from <-
            Stream.iterate(first, &next(&1, t.interval))
            |> Enum.take_while(&(not before?(bound(last), bound(&1)))),
          to = next(from, t.interval),
          not Enum.any?(existing, &overlaps?(&1, bound(from), bound(to))),
          name = partition_name(t.table, suffix(from, t.interval)),
          name not in skipped_before,
          do: {from, to, name}

    # Stop checking the DEFAULT partition once the batch is full.
    {planned, skipped} =
      Enum.reduce_while(periods, {[], []}, fn {from, to, name} = period, {planned, skipped} ->
        cond do
          length(planned) == budget ->
            {:halt, {planned, skipped}}

          default_has_rows?(repo, default, key, from, to, name) ->
            {:cont, {planned, [name | skipped]}}

          true ->
            {:cont, {[period | planned], skipped}}
        end
      end)

    created =
      for {from, to, name} <- Enum.reverse(planned) do
        create_partition(repo, t, key, name, from, to)
        Logger.info("ecto_partition: created #{name} [#{from}, #{to})")
        name
      end

    {printed_names(repo, created), Enum.reverse(skipped)}
  end

  # CREATE TABLE ... PARTITION OF would lock the parent against reads and
  # writes. ATTACH PARTITION doesn't, and has nothing to scan in a new table.
  # It creates the indexes, foreign keys, triggers and (Postgres 17) identity
  # itself. LIKE copies the rest, except where the table is stored.
  defp create_partition(repo, t, key, name, from, to) do
    parent = quote_name(t.table)

    %{rows: [[storage]]} =
      repo.query!(
        """
        SELECT concat(' USING ' || quote_ident(amname), ' TABLESPACE ' || quote_ident(spcname))
        FROM pg_class c
        LEFT JOIN pg_am a ON a.oid = c.relam
        LEFT JOIN pg_tablespace s ON s.oid = c.reltablespace
        WHERE c.oid = $1::text::regclass
        """,
        [parent]
      )

    repo.query!("""
    CREATE TABLE #{quote_name(name)}
    (LIKE #{parent} INCLUDING ALL EXCLUDING INDEXES EXCLUDING IDENTITY EXCLUDING STATISTICS EXCLUDING COMMENTS)
    #{storage}
    """)

    repo.query!("""
    ALTER TABLE #{parent} ATTACH PARTITION #{quote_name(name)}
    FOR VALUES FROM (#{literal(from, key)}) TO (#{literal(to, key)})
    """)
  end

  # Integer ranges follow the data: the current range is the one holding the
  # largest key. An index on the key (the primary key has one) keeps max fast.
  defp first_and_last(repo, %{interval: {:integer, size}} = t, key, _now) do
    %{rows: [[max]]} = repo.query!("SELECT max(#{key.expr}) FROM #{quote_name(t.table)}")
    current = period_start(max || 0, t.interval)
    {current, current + t.premake * size}
  end

  defp first_and_last(_repo, t, _key, now) do
    current = period_start(DateTime.to_date(now), t.interval)
    last = Date.shift(current, [{t.interval, t.premake}])

    # With backfill, start at the period holding the retention cutoff: its
    # upper bound is after the cutoff, so retention will not drop it.
    if t.backfill,
      do: {period_start(DateTime.to_date(cutoff(t, now)), t.interval), last},
      else: {current, last}
  end

  # Postgres refuses to create a partition for a range that has rows in the
  # DEFAULT partition, and the error aborts the whole transaction. Check first
  # and skip the period instead, so the other periods and retention still run.
  defp default_has_rows?(_repo, nil, _key, _from, _to, _name), do: false

  defp default_has_rows?(repo, default, key, from, to, name) do
    %{rows: [[found]]} =
      repo.query!("""
      SELECT EXISTS (SELECT 1 FROM #{default.name}
                     WHERE #{range(key, from, to)})
      """)

    if found do
      Logger.warning(
        "ecto_partition: skipped #{name}: default partition #{default.name} has rows in [#{from}, #{to}). " <>
          "Move them out with EctoPartition.split_default/3."
      )
    end

    found
  end

  defp range(key, from, to),
    do: "#{key.expr} >= #{literal(from, key)} AND #{key.expr} < #{literal(to, key)}"

  defp literal(int, _key) when is_integer(int), do: Integer.to_string(int)

  # The smallest UUIDv7 of that midnight: Unix milliseconds in the first 48
  # bits. The version bits stay zero, so ULIDs stored as uuid fit too.
  defp literal(date, %{uuid: true}) do
    ms = date |> bound() |> DateTime.to_unix(:millisecond)
    "'#{Ecto.UUID.cast!(<<ms::48, 0::80>>)}'"
  end

  defp literal(date, _key), do: "'#{date} 00:00:00+00'"

  defp printed_names(_repo, []), do: []

  defp printed_names(repo, names) do
    repo.query!(
      "SELECT n::regclass::text FROM unnest($1::text[]) WITH ORDINALITY AS u(n, i) ORDER BY i",
      [
        Enum.map(names, &quote_name/1)
      ]
    ).rows
    |> List.flatten()
  end

  # Postgres truncates identifiers to 63 bytes, which could give two periods
  # the same name. Shorten the table part and add a hash of it instead.
  defp partition_name(table, suffix) do
    {schema, rel} =
      case String.split(table, ".", parts: 2) do
        [schema, rel] -> {schema <> ".", rel}
        [rel] -> {"", rel}
      end

    tail = "_p" <> suffix

    if byte_size(rel <> tail) <= 63 do
      schema <> rel <> tail
    else
      hash = Base.encode16(<<:erlang.phash2(rel)::32>>, case: :lower)
      short = rel |> binary_part(0, 63 - byte_size(tail) - 9) |> String.replace_invalid("")
      schema <> short <> "_" <> hash <> tail
    end
  end

  defp expire(_repo, %{retention: nil}, _existing, _now, _budget, _skipped_before), do: {[], []}

  # Done by detach_concurrently/4, outside these transactions.
  defp expire(_repo, %{retention_action: :detach_concurrently}, _, _now, _budget, _skipped),
    do: {[], []}

  defp expire(repo, t, existing, now, budget, skipped_before) do
    # A detach pending partition is finished by finish_pending/4 instead.
    skip = skipped_before ++ pending(repo, t)

    expired =
      t
      |> expired(existing, now)
      |> Enum.reject(&(&1.name in skip))
      |> Enum.take(budget)

    {dropped, kept} = Enum.split_with(expired, &before_drop(t.before_drop, repo, &1))

    for %{name: name, to: to} <- dropped do
      case t.retention_action do
        :drop ->
          repo.query!("DROP TABLE #{name}")
          Logger.info("ecto_partition: dropped #{name} (upper bound #{to})")

        :detach ->
          repo.query!("ALTER TABLE #{quote_name(t.table)} DETACH PARTITION #{name}")
          Logger.info("ecto_partition: detached #{name} (upper bound #{to})")
      end
    end

    {Enum.map(dropped, & &1.name), Enum.map(kept, & &1.name)}
  end

  # Partitions whose data is all older than the retention cutoff.
  defp expired(t, existing, now) do
    cutoff = cutoff(t, now)

    Enum.filter(
      existing,
      &(match?(%DateTime{}, &1.to) and DateTime.compare(&1.to, cutoff) != :gt)
    )
  end

  # ponytail: session state (advisory lock, lock_timeout) across statements,
  # so this breaks behind transaction pooling; documented, not detected.
  # DETACH ... CONCURRENTLY can't run in a transaction block, so it runs after
  # the batches, without a transaction, each partition on a connection that
  # holds the advisory lock at session level. Other nodes' maintenance transactions wait
  # for it as usual: DETACH CONCURRENTLY only waits for transactions that hold
  # a lock on the parent, and a transaction waiting for the advisory lock
  # holds none.
  defp detach_concurrently(_repo, %{retention_action: action, retention: retention}, _now, _opts)
       when action != :detach_concurrently or retention == nil,
       do: {[], []}

  defp detach_concurrently(repo, t, now, opts) do
    %{rows: [[version]]} = repo.query!("SELECT current_setting('server_version_num')::int")

    check!(
      version >= 140_000,
      "retention_action: :detach_concurrently needs Postgres 14 or later"
    )

    existing = list(repo, t.table)

    if default = Enum.find(existing, & &1.default) do
      raise ArgumentError,
            "ecto_partition: retention_action: :detach_concurrently does not work on " <>
              "#{t.table}: it has a DEFAULT partition (#{default.name})"
    end

    # Pending ones are finished by finish_pending/4, not here.
    pending = pending(repo, t)
    expired = Enum.reject(expired(t, existing, now), &(&1.name in pending))

    check!(
      expired == [] or not repo.in_transaction?(),
      "retention_action: :detach_concurrently can't detach partitions inside a transaction"
    )

    # One checkout per partition, so each gets the whole :timeout (or the
    # repo's), like each batch gets its own transaction. Its wait for queries
    # using the table is bounded by lock_timeout.
    Enum.reduce_while(expired, {[], []}, &detach_checkout(repo, t, &1.name, now, opts, &2))
  end

  defp detach_checkout(repo, t, name, now, opts, {detached, kept} = acc) do
    fun = fn -> detach_locked(repo, t, name, now, opts) end

    case repo.checkout(fun, Keyword.take(opts, [:timeout])) do
      :detached -> {:cont, {detached ++ [name], kept}}
      :kept -> {:cont, {detached, kept ++ [name]}}
      :gone -> {:cont, acc}
      :pending -> {:halt, acc}
    end
  end

  defp detach_locked(repo, t, name, now, opts) do
    %{rows: [[old_timeout, oid]]} =
      repo.query!(
        "SELECT current_setting('lock_timeout'), $1::text::regclass::oid::int",
        [quote_name(t.table)]
      )

    repo.query!("SELECT pg_advisory_lock(hashtext('ecto_partition'), $1)", [oid])

    try do
      repo.query!("SELECT set_config('lock_timeout', $1, false)", ["#{opts[:lock_timeout]}ms"])
      detach_one(repo, t, name, now)
    after
      release(repo, oid, old_timeout)
    end
  end

  # By oid, so it works even if the table was renamed or dropped meanwhile.
  # If it fails anyway, the session is ended, so neither the lock nor the
  # setting stays on a pooled connection. It never raises, so an exception
  # from the detach is the one that reaches the caller.
  defp release(repo, oid, old_timeout) do
    repo.query!(
      "SELECT pg_advisory_unlock(hashtext('ecto_partition'), $1), set_config('lock_timeout', $2, false)",
      [oid, old_timeout]
    )
  rescue
    e ->
      Logger.error(
        "ecto_partition: could not release the advisory lock, closing the connection: " <>
          Exception.message(e)
      )

      repo.query("SELECT pg_terminate_backend(pg_backend_pid())")
  end

  # Read after the lock: another node may have detached the partition, or
  # left a detach pending (Postgres allows one per table). The hook runs in a
  # transaction of its own, so it can use Repo.stream, and right before the
  # detach, so a failed detach does not leave other partitions archived but
  # attached.
  defp detach_one(repo, t, name, now) do
    p = Enum.find(expired(t, list(repo, t.table), now), &(&1.name == name))
    pending = pending(repo, t)

    cond do
      pending != [] ->
        Logger.warning(
          "ecto_partition: not detaching partitions of #{t.table} while #{hd(pending)} is detach pending"
        )

        :pending

      p == nil ->
        :gone

      repo.transaction(fn -> before_drop(t.before_drop, repo, p) end) == {:ok, true} ->
        repo.query!("ALTER TABLE #{quote_name(t.table)} DETACH PARTITION #{name} CONCURRENTLY")
        Logger.info("ecto_partition: detached #{name} (upper bound #{p.to})")
        :detached

      true ->
        :kept
    end
  end

  # inhdetachpending is read through jsonb because Postgres before 14 has no
  # such column (and no pending partitions).
  defp pending(repo, t) do
    repo.query!(
      "SELECT inhrelid::regclass::text FROM pg_inherits i " <>
        "WHERE inhparent = $1::text::regclass AND (to_jsonb(i) ->> 'inhdetachpending')::boolean",
      [quote_name(t.table)]
    ).rows
    |> List.flatten()
  end

  # An interrupted DETACH ... CONCURRENTLY leaves its partition "detach
  # pending": Postgres refuses to detach it again, or to start another
  # concurrent detach on the table. Batches skip it, and this finishes it
  # with FINALIZE if it is expired. One that is not was detached by someone
  # else, so it is left alone. It runs after the batches in a transaction of
  # its own: FINALIZE waits for every older snapshot in the database, and
  # when that runs out of lock_timeout it only logs, the next run tries again.
  # ponytail: that wait includes another node's maintenance waiting for the
  # advisory lock; Postgres reports a deadlock after deadlock_timeout and
  # cancels one of the two, which then retries on its next run.
  defp finish_pending(_repo, %{retention: nil}, _now, _opts), do: []

  defp finish_pending(repo, t, now, opts) do
    expired = expired(t, list(repo, t.table), now)

    Enum.flat_map(pending(repo, t), fn name ->
      p = Enum.find(expired, &(&1.name == name))

      cond do
        p == nil ->
          Logger.warning(
            "ecto_partition: #{name} is detach pending but not expired, so it is left alone. " <>
              "Finish it with ALTER TABLE #{t.table} DETACH PARTITION #{name} FINALIZE"
          )

          []

        # A failed FINALIZE would abort the surrounding transaction.
        repo.in_transaction?() ->
          []

        true ->
          finalize(repo, t, p, opts)
      end
    end)
  end

  defp finalize(repo, t, p, opts) do
    {:ok, finished} =
      repo.transaction(
        fn -> finalize_locked(repo, t, p, opts) end,
        Keyword.take(opts, [:timeout])
      )

    finished
  rescue
    e in Postgrex.Error ->
      Logger.warning(
        "ecto_partition: could not finish detaching #{p.name}, the next run tries again: " <>
          Exception.message(e)
      )

      []
  end

  # With :drop the partition is dropped after FINALIZE, so before_drop runs
  # first, as for any dropped partition: whoever started the detach may not
  # have archived it.
  defp finalize_locked(repo, t, %{name: name} = p, opts) do
    lock!(repo, t, "pg_advisory_xact_lock")
    drop? = t.retention_action == :drop

    cond do
      # Another node may have finished it meanwhile.
      name not in pending(repo, t) ->
        []

      drop? and not before_drop(t.before_drop, repo, p) ->
        []

      true ->
        finalize = "ALTER TABLE #{quote_name(t.table)} DETACH PARTITION #{name} FINALIZE"
        drop = if drop?, do: ["DROP TABLE #{name}"], else: []

        with_lock_timeout(repo, opts[:lock_timeout], fn ->
          Enum.each([finalize | drop], &repo.query!/1)
        end)

        Logger.info("ecto_partition: finished detaching #{name}")
        [name]
    end
  end

  # Runs in the maintenance transaction, so the hook can read the partition
  # with Repo.stream and no other node drops it meanwhile.
  defp before_drop(nil, _repo, _partition), do: true

  defp before_drop(hook, repo, partition) do
    case call_hook(hook, repo, partition) do
      :ok ->
        true

      other ->
        Logger.error(
          "ecto_partition: kept #{partition.name}: before_drop returned #{inspect(other)}"
        )

        false
    end
  end

  defp call_hook({mod, fun, args}, repo, partition), do: apply(mod, fun, [repo, partition | args])
  defp call_hook(fun, repo, partition), do: fun.(repo, partition)

  defp cutoff(%{retention: {n, unit}}, now), do: DateTime.shift(now, [{unit, -n}])

  # A nil bound is MINVALUE or MAXVALUE. The DEFAULT partition has no range.
  defp overlaps?(%{default: true}, _from, _to), do: false

  defp overlaps?(%{from: a, to: b}, from, to),
    do: (a == nil or before?(a, to)) and (b == nil or before?(from, b))

  defp before?(%DateTime{} = a, %DateTime{} = b), do: DateTime.before?(a, b)
  defp before?(a, b) when is_integer(a) and is_integer(b), do: a < b

  defp before?(_, _),
    do: raise(ArgumentError, "ecto_partition: :interval does not match the partition key type")

  defp bound(int) when is_integer(int), do: int
  defp bound(date), do: DateTime.new!(date, ~T[00:00:00])

  defp period_start(int, {:integer, size}), do: Integer.floor_div(int, size) * size
  defp period_start(date, :day), do: date
  defp period_start(date, :week), do: Date.beginning_of_week(date, :monday)
  defp period_start(date, :month), do: Date.beginning_of_month(date)
  defp period_start(date, :year), do: %{date | month: 1, day: 1}

  defp next(int, {:integer, size}), do: int + size
  defp next(date, interval), do: Date.shift(date, [{interval, 1}])

  @doc false
  # For gen.convert: the first period start on or after the date.
  def next_start(date, interval) do
    start = period_start(date, interval)
    if start == date, do: date, else: next(start, interval)
  end

  defp suffix(int, {:integer, _size}), do: Integer.to_string(int)
  defp suffix(date, :day), do: Calendar.strftime(date, "%Y_%m_%d")
  defp suffix(date, :month), do: Calendar.strftime(date, "%Y_%m")
  defp suffix(date, :year), do: Calendar.strftime(date, "%Y")

  defp suffix(date, :week) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(date))
    "#{year}w#{String.pad_leading("#{week}", 2, "0")}"
  end

  defp quote_name(name) do
    name
    |> String.split(".", parts: 2)
    |> Enum.map_join(".", &~s("#{String.replace(&1, ~s("), ~s(""))}"))
  end

  defp normalize!(t) do
    t =
      t
      |> Keyword.validate!([
        :table,
        :interval,
        column: nil,
        premake: 3,
        retention: nil,
        retention_action: :drop,
        backfill: false,
        before_drop: nil
      ])
      |> Map.new()

    check!(t.table != nil, "missing :table")

    check!(
      t.interval in @intervals or match?({:integer, n} when is_integer(n) and n > 0, t.interval),
      ":interval must be :day, :week, :month, :year or {:integer, size}"
    )

    check!(
      not match?({:integer, _}, t.interval) or (t.retention == nil and not t.backfill),
      ":retention and :backfill need a time interval"
    )

    check!(is_integer(t.premake) and t.premake >= 0, ":premake must be a non-negative integer")

    check!(
      t.retention_action in [:drop, :detach, :detach_concurrently],
      ":retention_action must be :drop, :detach or :detach_concurrently"
    )

    check!(
      valid_retention?(t.retention),
      ":retention must be nil or {n, :day | :week | :month | :year} with n > 0"
    )

    check!(valid_backfill?(t), ":backfill must be a boolean and needs :retention")

    check!(
      valid_hook?(t.before_drop),
      ":before_drop must be a 2-arity function or {module, function, args}"
    )

    %{t | table: to_string(t.table)}
  end

  defp valid_retention?(nil), do: true
  defp valid_retention?({n, unit}) when is_integer(n) and n > 0, do: unit in @intervals
  defp valid_retention?(_), do: false

  defp valid_backfill?(%{backfill: false}), do: true
  defp valid_backfill?(%{backfill: true, retention: retention}), do: retention != nil
  defp valid_backfill?(_), do: false

  defp valid_hook?(nil), do: true
  defp valid_hook?(fun) when is_function(fun, 2), do: true
  defp valid_hook?({mod, fun, args}) when is_atom(mod) and is_atom(fun), do: is_list(args)
  defp valid_hook?(_), do: false

  defp check!(true, _message), do: :ok
  defp check!(false, message), do: raise(ArgumentError, "ecto_partition: " <> message)

  @doc false
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl true
  def init(opts) do
    opts =
      Keyword.validate!(opts, [
        :repo,
        :tables,
        :timeout,
        every: :timer.hours(1),
        lock_timeout: 5_000
      ])

    check!(is_atom(opts[:repo]) and opts[:repo] != nil, "missing :repo")
    check!(is_list(opts[:tables]), "missing :tables")
    check!(is_integer(opts[:every]) and opts[:every] > 0, ":every must be a positive integer")
    # Validate now so a bad config fails at boot, not an hour later.
    Enum.each(opts[:tables], &normalize!/1)
    Process.put(@status, %{repo: opts[:repo], tables: opts[:tables], runs: %{}})
    {:ok, Map.new(opts), {:continue, :maintain}}
  end

  @impl true
  def handle_continue(:maintain, state), do: {:noreply, run(state)}

  @impl true
  def handle_info(:maintain, state), do: {:noreply, run(state)}
  def handle_info(_other, state), do: {:noreply, state}

  defp run(state) do
    # One table at a time, so a broken table does not stop the others.
    for table <- state.tables do
      try do
        [%{skipped: skipped}] =
          maintain(
            state.repo,
            [table],
            state |> Map.take([:lock_timeout, :timeout]) |> Map.to_list()
          )

        put_run(table, nil, skipped)
      rescue
        e ->
          Logger.error(
            "ecto_partition: maintenance of #{table[:table]} failed: " <> Exception.message(e)
          )

          put_run(table, Exception.message(e), [])
      end
    end

    Process.send_after(self(), :maintain, state.every)
    state
  end

  # Read by overview/1.
  defp put_run(table, error, skipped) do
    run = %{at: DateTime.utc_now(), error: error, skipped: skipped}
    Process.put(@status, put_in(Process.get(@status).runs[table], run))
  end
end
