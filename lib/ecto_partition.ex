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

  @doc """
  Runs maintenance for each table, one transaction per table.

  Each transaction takes `pg_advisory_xact_lock` on the table name, so it is
  safe to run from several nodes at once. Returns what was done:

      [%{table: "events", created: ["events_p2027_03"], dropped: ["events_p2025_11"]}]

  With `retention_action: :detach`, `dropped` lists the detached partitions.

  Raises `ArgumentError` on bad options and `Postgrex.Error` on database errors.

  ## Options

    * `:now` - the time to compute periods from. Default `DateTime.utc_now()`.
    * `:lock_timeout` - milliseconds to wait for table locks while creating or
      dropping partitions. Default `5000`. This keeps a long-running query on
      the table from making maintenance queue up and block other queries.
  """
  def maintain(repo, tables, opts \\ []) do
    opts = Keyword.validate!(opts, now: nil, lock_timeout: 5_000)
    now = opts[:now] || DateTime.utc_now()
    tables = Enum.map(tables, &normalize!/1)
    Enum.map(tables, &maintain_table(repo, &1, now, opts[:lock_timeout]))
  end

  @doc """
  Lists the partitions of `table`, ordered by lower bound.

      [%{name: "events_p2026_12", from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z]}]

  `name` is the partition as Postgres prints it (schema-qualified if it is not
  on the search path). `from` and `to` are `nil` for a `DEFAULT` partition and
  for `MINVALUE`/`MAXVALUE` bounds.
  """
  def list(repo, table) do
    # The bound literal has an offset only for timestamptz columns. Everything
    # else (timestamp, date) is read as UTC, which is how we write it.
    sql = ~S"""
    WITH p AS (
      SELECT c.oid::regclass::text AS name,
             regexp_match(pg_get_expr(c.relpartbound, c.oid),
                          'FROM \(''([^'']+)''\) TO \(''([^'']+)''\)') AS b
      FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
      WHERE i.inhparent = $1::text::regclass
    )
    SELECT name,
           CASE WHEN b[1] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[1]::timestamptz
                ELSE b[1]::timestamp AT TIME ZONE 'UTC' END,
           CASE WHEN b[2] ~ ' .*[+-]\d\d(:\d\d)*$' THEN b[2]::timestamptz
                ELSE b[2]::timestamp AT TIME ZONE 'UTC' END
    FROM p ORDER BY 2 NULLS FIRST, 1
    """

    for [name, from, to] <- repo.query!(sql, [quote_name(to_string(table))]).rows do
      %{name: name, from: from, to: to}
    end
  end

  defp maintain_table(repo, t, now, lock_timeout) do
    {:ok, result} =
      repo.transaction(fn ->
        repo.query!("SELECT pg_advisory_xact_lock(hashtext('ecto_partition'), hashtext($1))", [
          t.table
        ])

        # Set after the advisory lock so waiting for another node is not limited.
        repo.query!("SELECT set_config('lock_timeout', $1, true)", ["#{lock_timeout}ms"])
        check_column!(repo, t)
        existing = list(repo, t.table)

        %{
          table: t.table,
          created: create_missing(repo, t, existing, now),
          dropped: expire(repo, t, existing, now)
        }
      end)

    result
  end

  defp check_column!(_repo, %{column: nil}), do: :ok

  defp check_column!(repo, t) do
    expected = "RANGE (#{t.column})"

    case repo.query!("SELECT pg_get_partkeydef($1::text::regclass)", [quote_name(t.table)]).rows do
      [[^expected]] ->
        :ok

      [[other]] ->
        raise ArgumentError,
              "#{t.table} is partitioned by #{inspect(other)}, expected #{expected}"
    end
  end

  defp create_missing(repo, t, existing, now) do
    first = period_start(DateTime.to_date(now), t.interval)

    for from <- Enum.take(Stream.iterate(first, &next(&1, t.interval)), t.premake + 1),
        to = next(from, t.interval),
        not Enum.any?(existing, &overlaps?(&1, midnight(from), midnight(to))) do
      name = t.table <> "_p" <> suffix(from, t.interval)

      repo.query!("""
      CREATE TABLE #{quote_name(name)} PARTITION OF #{quote_name(t.table)}
      FOR VALUES FROM ('#{from} 00:00:00+00') TO ('#{to} 00:00:00+00')
      """)

      Logger.info("ecto_partition: created #{name} [#{from}, #{to})")
      name
    end
  end

  defp expire(_repo, %{retention: nil}, _existing, _now), do: []

  defp expire(repo, t, existing, now) do
    {n, unit} = t.retention
    cutoff = DateTime.shift(now, [{unit, -n}])

    for %{name: name, to: %DateTime{} = to} <- existing, DateTime.compare(to, cutoff) != :gt do
      case t.retention_action do
        :drop ->
          repo.query!("DROP TABLE #{name}")
          Logger.info("ecto_partition: dropped #{name} (upper bound #{to})")

        :detach ->
          repo.query!("ALTER TABLE #{quote_name(t.table)} DETACH PARTITION #{name}")
          Logger.info("ecto_partition: detached #{name} (upper bound #{to})")
      end

      name
    end
  end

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
    |> String.split(".")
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
        retention_action: :drop
      ])
      |> Map.new()

    check!(t.table != nil, "missing :table")
    check!(t.interval in @intervals, ":interval must be one of #{inspect(@intervals)}")
    check!(is_integer(t.premake) and t.premake >= 0, ":premake must be a non-negative integer")
    check!(t.retention_action in [:drop, :detach], ":retention_action must be :drop or :detach")

    check!(
      match?(nil, t.retention) or
        match?({n, u} when is_integer(n) and n > 0 and u in @intervals, t.retention),
      ":retention must be nil or {n, :day | :week | :month} with n > 0"
    )

    %{t | table: to_string(t.table)}
  end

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
    # Validate now so a bad config fails at boot, not an hour later.
    Enum.each(opts[:tables], &normalize!/1)
    {:ok, Map.new(opts), {:continue, :maintain}}
  end

  @impl true
  def handle_continue(:maintain, state), do: {:noreply, run(state)}

  @impl true
  def handle_info(:maintain, state), do: {:noreply, run(state)}

  defp run(state) do
    try do
      maintain(state.repo, state.tables, lock_timeout: state.lock_timeout)
    rescue
      e -> Logger.error("ecto_partition: maintenance failed: " <> Exception.message(e))
    end

    Process.send_after(self(), :maintain, state.every)
    state
  end
end
