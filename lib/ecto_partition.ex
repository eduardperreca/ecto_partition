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

  ## Table options

    * `:table` - the partitioned parent table, optionally schema-qualified
      (`"audit.events"`). Required.
    * `:interval` - `:day`, `:week` (ISO weeks, starting Monday) or `:month`. Required.
    * `:column` - the partition key column. Optional. When given, maintenance
      raises if the table is not `PARTITION BY RANGE (column)`.
    * `:premake` - how many periods after the current one to create. Default `3`.
    * `:retention` - `{n, :day | :week | :month}`. Partitions whose upper bound
      is older than `now - n units` are removed. Default `nil` (keep everything).
    * `:retention_action` - `:drop` (default) or `:detach`. Detached partitions
      stay in the database as normal tables.
    * `:before_drop` - called as `fun.(repo, partition)` or
      `apply(mod, fun, [repo, partition | args])` before a partition is
      dropped or detached, inside the maintenance transaction. Return `:ok`
      to go ahead. Anything else keeps the partition, logs an error and lists
      it under `skipped`. Use it to archive the rows first. If the hook
      raises, or a query in it fails, the run for that table fails.
    * `:backfill` - when `true`, also create missing partitions for past
      periods inside the retention window, for rows that arrive late or after
      an outage. Needs `:retention`. Default `false`.

  ## Process options

    * `:repo`, `:tables` - required.
    * `:every` - milliseconds between runs. Default one hour.
    * `:lock_timeout` - see `maintain/3`.
    * `:name` - optional process name.

  All bounds are UTC midnights. Existing partitions are read from the catalog,
  so partitions you created by hand are respected as long as they do not
  overlap the ones this library would create.
  """

  use GenServer
  require Logger

  @intervals [:day, :week, :month]

  @type partition :: %{
          name: String.t(),
          from: DateTime.t() | nil,
          to: DateTime.t() | nil,
          default: boolean()
        }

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

  With `retention_action: :detach`, `dropped` lists the detached partitions.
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
  """
  @spec maintain(Ecto.Repo.t(), [keyword()], keyword()) :: [result()]
  def maintain(repo, tables, opts \\ []) do
    # :batch_size is internal, for tests.
    opts = Keyword.validate!(opts, now: nil, lock_timeout: 5_000, batch_size: 10)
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
    # The bound literal has an offset only for timestamptz columns. Everything
    # else (timestamp, date) is read as UTC, which is how we write it.
    sql = ~S"""
    WITH p AS (
      SELECT c.oid::regclass::text AS name,
             pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT' AS def,
             regexp_match(pg_get_expr(c.relpartbound, c.oid),
                          'FROM \(''([^'']+)''\) TO \(''([^'']+)''\)') AS b
      FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
      WHERE i.inhparent = $1::text::regclass
    )
    SELECT name,
           CASE WHEN b[1] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[1]::timestamptz
                ELSE b[1]::timestamp AT TIME ZONE 'UTC' END,
           CASE WHEN b[2] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[2]::timestamptz
                ELSE b[2]::timestamp AT TIME ZONE 'UTC' END,
           def
    FROM p ORDER BY 2 NULLS FIRST, 1
    """

    for [name, from, to, default] <- repo.query!(sql, [quote_name(to_string(table))]).rows do
      %{name: name, from: from, to: to, default: default}
    end
  end

  defp maintain_table(repo, t, now, opts) do
    meta = %{repo: repo, table: t.table}
    acc = %{table: t.table, created: [], dropped: [], skipped: []}

    :telemetry.span([:ecto_partition, :maintain], meta, fn ->
      result = run_batches(repo, t, now, opts, acc)
      {result, Map.merge(meta, Map.take(result, [:created, :dropped, :skipped]))}
    end)
  end

  # Each transaction makes at most :batch_size changes. Every new or dropped
  # partition holds locks until commit, so doing hundreds at once (a first
  # run with backfill on a daily table) could run out of lock table space
  # (max_locks_per_transaction). Batches repeat until one has room to spare.
  defp run_batches(repo, t, now, opts, acc) do
    batch = run_transaction(repo, t, now, opts, acc.skipped)

    acc = %{
      acc
      | created: acc.created ++ batch.created,
        dropped: acc.dropped ++ batch.dropped,
        skipped: acc.skipped ++ batch.skipped
    }

    if length(batch.created) + length(batch.dropped) + length(batch.kept) < opts[:batch_size],
      do: acc,
      else: run_batches(repo, t, now, opts, acc)
  end

  defp run_transaction(repo, t, now, opts, skipped_before) do
    {:ok, result} =
      repo.transaction(fn ->
        # Keyed on the table's oid, so "events" and "public.events" share a lock.
        # This also raises early if the table does not exist.
        repo.query!(
          "SELECT pg_advisory_xact_lock(hashtext('ecto_partition'), $1::text::regclass::oid::int)",
          [quote_name(t.table)]
        )

        key = partition_key!(repo, t)
        existing = list(repo, t.table)

        # Set after the advisory lock so waiting for another node is not
        # limited, and restored after so a surrounding transaction (such as a
        # migration) keeps its own setting.
        %{rows: [[old_timeout]]} = repo.query!("SHOW lock_timeout")
        repo.query!("SELECT set_config('lock_timeout', $1, true)", ["#{opts[:lock_timeout]}ms"])
        budget = opts[:batch_size]
        {created, skipped} = create_missing(repo, t, key, existing, now, budget, skipped_before)

        {dropped, kept} =
          expire(repo, t, existing, now, budget - length(created), skipped_before)

        repo.query!("SELECT set_config('lock_timeout', $1, true)", [old_timeout])

        %{created: created, dropped: dropped, skipped: skipped ++ kept, kept: kept}
      end)

    result
  end

  # Returns the partition key expression, e.g. "inserted_at".
  defp partition_key!(repo, t) do
    %{rows: rows} =
      repo.query!(
        "SELECT pg_get_partkeydef(partrelid) FROM pg_partitioned_table WHERE partrelid = $1::text::regclass",
        [quote_name(t.table)]
      )

    case rows do
      [["RANGE (" <> rest]] ->
        # Only the last ")": an expression key ends in "))".
        key = binary_part(rest, 0, byte_size(rest) - 1)

        if t.column && key != to_string(t.column) do
          raise ArgumentError,
                "ecto_partition: #{t.table} is partitioned by RANGE (#{key}), expected RANGE (#{t.column})"
        end

        key

      _ ->
        raise ArgumentError, "ecto_partition: #{t.table} is not a range-partitioned table"
    end
  end

  defp create_missing(repo, t, key, existing, now, budget, skipped_before) do
    current = period_start(DateTime.to_date(now), t.interval)
    last = Date.shift(current, [{t.interval, t.premake}])

    # With backfill, start at the period holding the retention cutoff: its
    # upper bound is after the cutoff, so retention will not drop it.
    first =
      if t.backfill,
        do: period_start(DateTime.to_date(cutoff(t, now)), t.interval),
        else: current

    default = Enum.find(existing, & &1.default)

    periods =
      for from <-
            Stream.iterate(first, &next(&1, t.interval))
            |> Enum.take_while(&(Date.compare(&1, last) != :gt)),
          to = next(from, t.interval),
          not Enum.any?(existing, &overlaps?(&1, midnight(from), midnight(to))),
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
        repo.query!("""
        CREATE TABLE #{quote_name(name)} PARTITION OF #{quote_name(t.table)}
        FOR VALUES FROM (#{literal(from)}) TO (#{literal(to)})
        """)

        Logger.info("ecto_partition: created #{name} [#{from}, #{to})")
        name
      end

    {printed_names(repo, created), Enum.reverse(skipped)}
  end

  # Postgres refuses to create a partition for a range that has rows in the
  # DEFAULT partition, and the error aborts the whole transaction. Check first
  # and skip the period instead, so the other periods and retention still run.
  defp default_has_rows?(_repo, nil, _key, _from, _to, _name), do: false

  defp default_has_rows?(repo, default, key, from, to, name) do
    %{rows: [[found]]} =
      repo.query!("""
      SELECT EXISTS (SELECT 1 FROM #{default.name}
                     WHERE #{key} >= #{literal(from)} AND #{key} < #{literal(to)})
      """)

    if found do
      Logger.warning(
        "ecto_partition: skipped #{name}: default partition #{default.name} has rows in [#{from}, #{to}). " <>
          "Move them out of the default partition and the next run will create it."
      )
    end

    found
  end

  defp literal(date), do: "'#{date} 00:00:00+00'"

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

  defp expire(repo, t, existing, now, budget, skipped_before) do
    cutoff = cutoff(t, now)

    expired =
      existing
      |> Enum.filter(fn p ->
        match?(%DateTime{}, p.to) and DateTime.compare(p.to, cutoff) != :gt and
          p.name not in skipped_before
      end)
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

  # Partitions without both bounds (DEFAULT, MINVALUE, MAXVALUE) are skipped
  # here. If one of them really overlaps, Postgres rejects the CREATE.
  defp overlaps?(%{from: %DateTime{} = a, to: %DateTime{} = b}, from, to),
    do: DateTime.before?(a, to) and DateTime.after?(b, from)

  defp overlaps?(_, _, _), do: false

  defp period_start(date, :day), do: date
  defp period_start(date, :week), do: Date.beginning_of_week(date, :monday)
  defp period_start(date, :month), do: Date.beginning_of_month(date)

  defp next(date, interval), do: Date.shift(date, [{interval, 1}])

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00])

  defp suffix(date, :day), do: Calendar.strftime(date, "%Y_%m_%d")
  defp suffix(date, :month), do: Calendar.strftime(date, "%Y_%m")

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
    check!(t.interval in @intervals, ":interval must be one of #{inspect(@intervals)}")
    check!(is_integer(t.premake) and t.premake >= 0, ":premake must be a non-negative integer")
    check!(t.retention_action in [:drop, :detach], ":retention_action must be :drop or :detach")

    check!(
      valid_retention?(t.retention),
      ":retention must be nil or {n, :day | :week | :month} with n > 0"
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
    opts = Keyword.validate!(opts, [:repo, :tables, every: :timer.hours(1), lock_timeout: 5_000])
    check!(is_atom(opts[:repo]) and opts[:repo] != nil, "missing :repo")
    check!(is_list(opts[:tables]), "missing :tables")
    check!(is_integer(opts[:every]) and opts[:every] > 0, ":every must be a positive integer")
    # Validate now so a bad config fails at boot, not an hour later.
    Enum.each(opts[:tables], &normalize!/1)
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
        maintain(state.repo, [table], lock_timeout: state.lock_timeout)
      rescue
        e ->
          Logger.error(
            "ecto_partition: maintenance of #{table[:table]} failed: " <> Exception.message(e)
          )
      end
    end

    Process.send_after(self(), :maintain, state.every)
    state
  end
end
