defmodule EctoPartitionTest do
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias EctoPartition.TestRepo, as: Repo
  alias Mix.Tasks.EctoPartition.Status

  @long "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  @cleanup ~s(DROP TABLE IF EXISTS events, events_default, events_p2026_01, events_old, plain, #{@long}, "my ""events""" CASCADE)

  setup do
    Repo.query!(@cleanup)
    on_exit(fn -> Repo.query!(@cleanup) end)
  end

  defp create_events(type) do
    Repo.query!("CREATE TABLE events (id bigint, at #{type} NOT NULL) PARTITION BY RANGE (at)")
  end

  defp names, do: Enum.map(EctoPartition.list(Repo, "events"), & &1.name)

  test "monthly partitions on a timestamptz column" do
    create_events("timestamptz")
    table = [table: "events", column: :at, interval: :month, premake: 2]

    assert [%{created: ["events_p2026_12", "events_p2027_01", "events_p2027_02"], dropped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    assert [
             %{from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z]},
             %{from: ~U[2027-01-01 00:00:00.000000Z], to: ~U[2027-02-01 00:00:00.000000Z]},
             %{from: ~U[2027-02-01 00:00:00.000000Z], to: ~U[2027-03-01 00:00:00.000000Z]}
           ] = EctoPartition.list(Repo, "events")

    Repo.query!("INSERT INTO events VALUES (1, '2027-02-28 23:59:59+00')")
  end

  test "yearly partitions, with retention and backfill in years" do
    create_events("timestamptz")
    table = [table: "events", column: :at, interval: :year, premake: 1]

    # From a leap day, which other years do not have.
    assert [%{created: ["events_p2024", "events_p2025"], dropped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2024-02-29 10:00:00Z])

    assert [
             %{from: ~U[2024-01-01 00:00:00.000000Z], to: ~U[2025-01-01 00:00:00.000000Z]},
             %{from: ~U[2025-01-01 00:00:00.000000Z], to: ~U[2026-01-01 00:00:00.000000Z]}
           ] = EctoPartition.list(Repo, "events")

    Repo.query!("INSERT INTO events VALUES (1, '2025-12-31 23:59:59+00')")

    # Cutoff is 2026-12-26: 2024 and 2025 are entirely older than that.
    table = Keyword.merge(table, retention: {2, :year}, backfill: true)

    assert [
             %{
               created: ["events_p2026", "events_p2027", "events_p2028", "events_p2029"],
               dropped: ["events_p2024", "events_p2025"]
             }
           ] = EctoPartition.maintain(Repo, [table], now: ~U[2028-12-26 10:00:00Z])
  end

  test "weekly partitions on a timestamp column use ISO weeks" do
    create_events("timestamp")
    table = [table: "events", interval: :week, premake: 2]
    EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    assert names() == ["events_p2026w52", "events_p2026w53", "events_p2027w01"]

    assert %{from: ~U[2026-12-21 00:00:00.000000Z], to: ~U[2026-12-28 00:00:00.000000Z]} =
             hd(EctoPartition.list(Repo, "events"))
  end

  test "daily partitions on a date column" do
    create_events("date")

    EctoPartition.maintain(Repo, [[table: "events", interval: :day, premake: 1]],
      now: ~U[2026-12-31 23:00:00Z]
    )

    assert [
             %{name: "events_p2026_12_31", from: ~U[2026-12-31 00:00:00.000000Z]},
             %{name: "events_p2027_01_01", to: ~U[2027-01-02 00:00:00.000000Z]}
           ] = EctoPartition.list(Repo, "events")

    Repo.query!("INSERT INTO events VALUES (1, '2027-01-01')")
  end

  # A UUIDv7 made at that time, with the other bits set.
  defp uuid7(time) do
    ms = time |> DateTime.to_unix(:millisecond)
    Ecto.UUID.cast!(<<ms::48, 7::4, 0xFFF::12, 2::2, 0x3FFFFFFFFFFFFFFF::62>>)
  end

  test "monthly partitions on a UUIDv7 primary key" do
    Repo.query!("CREATE TABLE events (id uuid PRIMARY KEY, name text) PARTITION BY RANGE (id)")
    Repo.query!("CREATE TABLE plain (event_id uuid REFERENCES events (id))")
    table = [table: "events", column: :id, interval: :month, premake: 1]

    assert [%{created: ["events_p2026_12", "events_p2027_01"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    assert [
             %{from: ~U[2026-12-01 00:00:00.000000Z], to: ~U[2027-01-01 00:00:00.000000Z]},
             %{from: ~U[2027-01-01 00:00:00.000000Z], to: ~U[2027-02-01 00:00:00.000000Z]}
           ] = EctoPartition.list(Repo, "events")

    # The first and last millisecond of December are in its partition.
    for {time, partition} <- [
          {~U[2026-12-01 00:00:00.000Z], "events_p2026_12"},
          {~U[2026-12-31 23:59:59.999Z], "events_p2026_12"},
          {~U[2027-01-01 00:00:00.000Z], "events_p2027_01"}
        ] do
      assert %{rows: [[^partition]]} =
               Repo.query!(
                 "INSERT INTO events VALUES ('#{uuid7(time)}') RETURNING tableoid::regclass::text"
               )
    end

    # Running again changes nothing, and retention drops December.
    assert [%{created: [], dropped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    Repo.query!("DROP TABLE plain")

    assert [%{created: ["events_p2027_02", "events_p2027_03"], dropped: ["events_p2026_12"]}] =
             EctoPartition.maintain(Repo, [table ++ [retention: {1, :month}]],
               now: ~U[2027-02-01 00:00:00Z]
             )
  end

  test "UUIDv7 keys with a DEFAULT partition and a hand-made last partition" do
    Repo.query!("CREATE TABLE events (id uuid PRIMARY KEY) PARTITION BY RANGE (id)")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events VALUES ('#{uuid7(~U[2026-12-05 00:00:00Z])}')")
    table = [table: "events", interval: :month, premake: 0]
    now = [now: ~U[2026-12-26 10:00:00Z]]

    assert [%{created: [], skipped: ["events_p2026_12"]}] =
             EctoPartition.maintain(Repo, [table], now)

    assert 1 = EctoPartition.split_default(Repo, table, ~D[2026-12-01])

    Repo.query!(
      "CREATE TABLE plain PARTITION OF events FOR VALUES " <>
        "FROM ('#{uuid7(~U[2027-01-01 00:00:00Z])}') TO ('ffffffff-ffff-ffff-ffff-ffffffffffff')"
    )

    assert %{from: %DateTime{year: 2027}, to: nil, default: false} =
             Enum.find(EctoPartition.list(Repo, "events"), &(&1.name == "plain"))

    assert [%{created: [], skipped: []}] =
             EctoPartition.maintain(Repo, [Keyword.put(table, :premake, 3)], now)
  end

  test "a uuid key needs a time interval" do
    Repo.query!("CREATE TABLE events (id uuid PRIMARY KEY) PARTITION BY RANGE (id)")

    assert_raise ArgumentError, ~r/partitioned by a uuid/, fn ->
      EctoPartition.maintain(Repo, [[table: "events", interval: {:integer, 10}]])
    end
  end

  test "integer ranges follow the largest key" do
    Repo.query!("CREATE TABLE events (id bigint NOT NULL) PARTITION BY RANGE (id)")
    table = [table: "events", column: :id, interval: {:integer, 1000}, premake: 2]

    assert [%{created: ["events_p0", "events_p1000", "events_p2000"]}] =
             EctoPartition.maintain(Repo, [table])

    assert %{from: 0, to: 1000, default: false} = hd(EctoPartition.list(Repo, "events"))

    Repo.query!("INSERT INTO events VALUES (2500)")
    assert [%{created: ["events_p3000", "events_p4000"]}] = EctoPartition.maintain(Repo, [table])

    output = capture_io(fn -> Status.run(["-r", inspect(Repo), "events"]) end)
    assert output =~ ~r/events_p3000\s+3000\s+4000/
  end

  test "integer ranges do not take retention" do
    assert_raise ArgumentError, ~r/need a time interval/, fn ->
      EctoPartition.maintain(Repo, [
        [table: "events", interval: {:integer, 10}, retention: {1, :day}]
      ])
    end
  end

  test "retention drops partitions older than the cutoff" do
    create_events("timestamptz")
    table = [table: "events", interval: :month, premake: 2]
    EctoPartition.maintain(Repo, [table], now: ~U[2026-01-10 00:00:00Z])

    # Cutoff is 2026-03-10: January and February are entirely older than that.
    table = Keyword.merge(table, premake: 0, retention: {3, :month})

    assert [%{created: ["events_p2026_06"], dropped: ["events_p2026_01", "events_p2026_02"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-06-10 00:00:00Z])

    assert names() == ["events_p2026_03", "events_p2026_06"]
  end

  test "retention_action: :detach keeps the table" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    table = [
      table: "events",
      interval: :month,
      premake: 0,
      retention: {1, :month},
      retention_action: :detach
    ]

    assert [%{dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-03-01 00:00:00Z])

    assert names() == ["events_p2026_03"]
    Repo.query!("SELECT 1 FROM events_p2026_01")
  end

  defp pending do
    Repo.query!(
      "SELECT inhrelid::regclass::text FROM pg_inherits WHERE inhparent = 'events'::regclass AND inhdetachpending"
    ).rows
  end

  defp detach_concurrently(opts \\ []) do
    Keyword.merge(
      [
        table: "events",
        interval: :month,
        premake: 0,
        retention: {1, :month},
        retention_action: :detach_concurrently
      ],
      opts
    )
  end

  test "retention_action: :detach_concurrently detaches outside a transaction" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    hook = fn repo, _p -> if repo.in_transaction?(), do: :ok, else: :not_in_transaction end

    assert [%{created: [], dropped: ["events_p2026_01"], skipped: []}] =
             EctoPartition.maintain(Repo, [detach_concurrently(before_drop: hook)],
               now: ~U[2026-03-01 00:00:00Z]
             )

    assert names() == ["events_p2026_02", "events_p2026_03"]
    Repo.query!("SELECT 1 FROM events_p2026_01")

    # The pooled connection gets its lock_timeout back.
    assert %{rows: [["0"]]} = Repo.query!("SHOW lock_timeout")
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test ":detach_concurrently archives and detaches one partition at a time" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 3]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    hook = fn _repo, p ->
      if p.name == "events_p2026_02", do: raise("upload failed"), else: :ok
    end

    assert_raise RuntimeError, "upload failed", fn ->
      EctoPartition.maintain(Repo, [detach_concurrently(before_drop: hook)],
        now: ~U[2026-04-01 00:00:00Z]
      )
    end

    # The partition before the failing one is already detached.
    assert names() == ["events_p2026_02", "events_p2026_03", "events_p2026_04"]
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test "the concurrent detach releases its lock when the table is renamed meanwhile" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    hook = fn repo, _p -> repo.query!("ALTER TABLE events RENAME TO events_renamed") && :ok end

    assert_raise Postgrex.Error, ~r/relation "events" does not exist/, fn ->
      EctoPartition.maintain(Repo, [detach_concurrently(before_drop: hook)],
        now: ~U[2026-03-01 00:00:00Z]
      )
    end

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM pg_locks l JOIN pg_database d ON d.oid = l.database " <>
                 "WHERE locktype = 'advisory' AND datname = current_database()"
             )
  after
    Repo.query!("DROP TABLE IF EXISTS events_renamed CASCADE")
  end

  test "an interrupted concurrent detach is finished by the next run" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    # A transaction reading the table makes DETACH CONCURRENTLY wait for it,
    # after the partition is already marked as pending.
    parent = self()

    reader =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT count(*) FROM events")
          send(parent, :reading)
          receive do: (:done -> :ok)
        end)
      end)

    assert_receive :reading

    assert_raise Postgrex.Error, ~r/lock timeout/, fn ->
      EctoPartition.maintain(Repo, [detach_concurrently()],
        now: ~U[2026-03-01 00:00:00Z],
        lock_timeout: 100
      )
    end

    assert pending() == [["events_p2026_01"]]
    send(reader.pid, :done)
    Task.await(reader)

    assert [%{dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [detach_concurrently()], now: ~U[2026-03-01 00:00:00Z])

    assert pending() == []
    assert names() == ["events_p2026_02", "events_p2026_03"]
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  # Starts a concurrent detach of name and cuts it off, as a crash would.
  defp leave_pending(name) do
    reader = hold("SELECT count(*) FROM events")

    Repo.checkout(fn ->
      Repo.query!("SET lock_timeout = '100ms'")
      assert {:error, _} = Repo.query("ALTER TABLE events DETACH PARTITION #{name} CONCURRENTLY")
      Repo.query!("RESET lock_timeout")
    end)

    Task.await(reader)
    assert pending() == [[name]]
  end

  test "a pending partition that has not expired is left alone" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 3]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    # Someone detached April by hand and was cut off.
    leave_pending("events_p2026_04")

    log =
      capture_log(fn ->
        assert [%{created: [], dropped: []}] =
                 EctoPartition.maintain(Repo, [detach_concurrently(premake: 1)],
                   now: ~U[2026-03-10 00:00:00Z]
                 )
      end)

    assert log =~ "events_p2026_04 is detach pending but not expired"
    # January has expired, but Postgres allows one pending detach per table.
    assert log =~ "not detaching partitions of events while events_p2026_04 is detach pending"
    assert pending() == [["events_p2026_04"]]
    assert "events_p2026_01" in names()
  after
    Repo.query("ALTER TABLE events DETACH PARTITION events_p2026_04 FINALIZE")
    Repo.query!("DROP TABLE IF EXISTS events_p2026_04")
  end

  test "with :drop a pending partition is archived before it is dropped" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    leave_pending("events_p2026_01")
    parent = self()
    hook = fn _repo, p -> send(parent, {:archived, p.name}) && :ok end
    table = [table: "events", interval: :month, retention: {1, :month}, before_drop: hook]

    assert [%{dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-03-01 00:00:00Z])

    assert_received {:archived, "events_p2026_01"}
    refute_received {:archived, _}
    assert {:error, _} = Repo.query("SELECT 1 FROM events_p2026_01")
  end

  test "a pending partition does not count as something to detach in a transaction" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    leave_pending("events_p2026_01")

    assert {:ok, [%{dropped: []}]} =
             Repo.transaction(fn ->
               EctoPartition.maintain(Repo, [detach_concurrently()],
                 now: ~U[2026-03-01 00:00:00Z]
               )
             end)
  after
    Repo.query("ALTER TABLE events DETACH PARTITION events_p2026_01 FINALIZE")
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test "a FINALIZE that has to wait does not stop new partitions" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    leave_pending("events_p2026_01")
    # FINALIZE waits for every older snapshot, like this one.
    hold(["SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "SELECT 1"])
    table = [table: "events", interval: :month, premake: 2, retention: {1, :month}]

    log =
      capture_log(fn ->
        assert [%{created: ["events_p2026_04", "events_p2026_05"], dropped: []}] =
                 EctoPartition.maintain(Repo, [table],
                   now: ~U[2026-03-01 00:00:00Z],
                   lock_timeout: 200
                 )
      end)

    assert log =~ "could not finish detaching events_p2026_01"
    assert pending() == [["events_p2026_01"]]
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test "a pending detach is finished with retention_action: :detach too" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    leave_pending("events_p2026_01")

    table = [
      table: "events",
      interval: :month,
      premake: 2,
      retention: {1, :month},
      retention_action: :detach
    ]

    assert [%{created: ["events_p2026_04", "events_p2026_05"], dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-03-01 00:00:00Z])

    assert pending() == []
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test "concurrent runs detach each partition once" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :day, premake: 9]],
      now: ~U[2026-12-01 00:00:00Z]
    )

    table = detach_concurrently(interval: :day, retention: {1, :day})

    dropped =
      1..4
      |> Enum.map(fn _ ->
        Task.async(fn -> EctoPartition.maintain(Repo, [table], now: ~U[2026-12-08 00:00:00Z]) end)
      end)
      |> Enum.flat_map(&Task.await/1)
      |> Enum.flat_map(& &1.dropped)

    assert Enum.sort(dropped) == Enum.map(1..6, &"events_p2026_12_0#{&1}")
  after
    Repo.query!("DROP TABLE IF EXISTS #{Enum.map_join(1..6, ", ", &"events_p2026_12_0#{&1}")}")
  end

  test ":detach_concurrently refuses a table with a DEFAULT partition" do
    create_events("timestamptz")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")

    assert_raise ArgumentError, ~r/it has a DEFAULT partition \(events_default\)/, fn ->
      EctoPartition.maintain(Repo, [detach_concurrently()])
    end
  end

  test ":detach_concurrently refuses to detach inside a transaction" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    assert_raise ArgumentError, ~r/inside a transaction/, fn ->
      Repo.transaction(fn ->
        EctoPartition.maintain(Repo, [detach_concurrently()], now: ~U[2026-03-01 00:00:00Z])
      end)
    end

    # With nothing to detach it works in a migration too.
    assert {:ok, [%{created: ["events_p2026_02"]}]} =
             Repo.transaction(fn ->
               EctoPartition.maintain(Repo, [detach_concurrently(retention: {3, :month})],
                 now: ~U[2026-02-10 00:00:00Z]
               )
             end)
  end

  test "partitions are created while a query is using the table" do
    create_events("timestamptz")
    table = [table: "events", interval: :month, premake: 0, retention: {1, :month}]
    EctoPartition.maintain(Repo, [table], now: ~U[2026-10-15 00:00:00Z])
    holder = hold("SELECT count(*) FROM events")

    # The expired partition can't be dropped meanwhile, which fails the run,
    # but the new one is already there.
    assert_raise Postgrex.Error, ~r/lock timeout/, fn ->
      EctoPartition.maintain(Repo, [table], now: ~U[2026-12-15 00:00:00Z], lock_timeout: 100)
    end

    assert names() == ["events_p2026_10", "events_p2026_12"]
    Task.await(holder)
  end

  # What the catalog says about a table, without the names Postgres makes up.
  defp describe_table(name) do
    for sql <- [
          """
          SELECT attname, format_type(atttypid, atttypmod), attnotnull, attgenerated::text, attidentity::text,
                 attstorage::text, attislocal, attinhcount, attcollation, pg_get_expr(adbin, adrelid)
          FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
          WHERE attrelid = $1::text::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum
          """,
          """
          SELECT replace(conname, $1, ''), contype::text, conislocal, coninhcount, convalidated, pg_get_constraintdef(oid)
          FROM pg_constraint WHERE conrelid = $1::text::regclass ORDER BY 2, 6, 1
          """,
          """
          SELECT replace(pg_get_indexdef(indexrelid), $1, ''), indisvalid, indisprimary, relispartition
          FROM pg_index JOIN pg_class c ON c.oid = indexrelid WHERE indrelid = $1::text::regclass ORDER BY 1
          """,
          "SELECT tgname, tgenabled::text, tgtype FROM pg_trigger WHERE tgrelid = $1::text::regclass AND NOT tgisinternal ORDER BY 1",
          "SELECT relam, reltablespace, relpersistence::text, relkind::text FROM pg_class WHERE oid = $1::text::regclass"
        ],
        do: Repo.query!(sql, [name]).rows
  end

  test "a new partition is the same as one made with PARTITION OF" do
    Repo.query!("CREATE TABLE plain (id bigint PRIMARY KEY)")

    Repo.query!("""
    CREATE TABLE events (
      id bigserial, number bigint GENERATED BY DEFAULT AS IDENTITY,
      at timestamptz NOT NULL DEFAULT now(), dropped text,
      name text COLLATE "C" NOT NULL DEFAULT 'x' CONSTRAINT name_ok CHECK (name <> ''),
      size int GENERATED ALWAYS AS (length(name)) STORED,
      plain_id bigint REFERENCES plain (id) ON DELETE CASCADE,
      PRIMARY KEY (id, at), UNIQUE (name, at)
    ) PARTITION BY RANGE (at)
    """)

    Repo.query!("ALTER TABLE events DROP COLUMN dropped")
    Repo.query!("ALTER TABLE events ALTER COLUMN name SET STORAGE EXTERNAL")
    Repo.query!("CREATE INDEX ON events (lower(name)) WHERE size > 1")

    Repo.query!(
      "CREATE TRIGGER keep BEFORE UPDATE ON events FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()"
    )

    # Referenced by another table too.
    Repo.query!(
      "CREATE TABLE #{@long} (id bigint, at timestamptz, FOREIGN KEY (id, at) REFERENCES events)"
    )

    Repo.query!(
      "CREATE TABLE events_p2026_01 PARTITION OF events FOR VALUES FROM ('2026-01-01 00:00:00+00') TO ('2026-02-01 00:00:00+00')"
    )

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]],
      now: ~U[2026-02-10 00:00:00Z]
    )

    assert describe_table("events_p2026_02") == describe_table("events_p2026_01")
    Repo.query!("INSERT INTO events (at, name) VALUES ('2026-02-03', 'abc')")

    assert %{rows: [[3, 1]]} = Repo.query!("SELECT size, number FROM events_p2026_02")
  end

  test "running twice changes nothing" do
    create_events("timestamptz")
    table = [table: "events", interval: :week, premake: 4, retention: {8, :week}]
    now = ~U[2026-12-26 10:00:00Z]

    EctoPartition.maintain(Repo, [table], now: now)
    before = EctoPartition.list(Repo, "events")

    assert [%{created: [], dropped: []}] = EctoPartition.maintain(Repo, [table], now: now)
    assert EctoPartition.list(Repo, "events") == before
  end

  test "partitions created by hand are respected" do
    create_events("timestamptz")

    Repo.query!(
      "CREATE TABLE q1 PARTITION OF events FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-04-01 00:00:00+00')"
    )

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 4]],
      now: ~U[2026-12-26 10:00:00Z]
    )

    assert names() == ["events_p2026_12", "q1", "events_p2027_04"]
  after
    Repo.query!("DROP TABLE IF EXISTS q1")
  end

  test "partitions bounded by MINVALUE or MAXVALUE are respected" do
    create_events("timestamptz")

    Repo.query!(
      "CREATE TABLE events_old PARTITION OF events FOR VALUES FROM (MINVALUE) TO ('2027-01-01 00:00:00+00')"
    )

    Repo.query!(
      "CREATE TABLE events_future PARTITION OF events FOR VALUES FROM ('2027-03-01 00:00:00+00') TO (MAXVALUE)"
    )

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 4]],
      now: ~U[2026-12-26 10:00:00Z]
    )

    assert names() == ["events_old", "events_p2027_01", "events_p2027_02", "events_future"]
  end

  test "concurrent runs create each partition once" do
    create_events("timestamptz")
    table = [table: "events", interval: :day, premake: 30]

    results =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> EctoPartition.maintain(Repo, [table]) end) end)
      |> Enum.flat_map(&Task.await/1)
      |> Enum.flat_map(& &1.created)

    assert length(results) == 31
    assert length(names()) == 31
  end

  test "wrong :column raises" do
    create_events("timestamptz")

    assert_raise ArgumentError, ~r/expected RANGE \(inserted_at\)/, fn ->
      EctoPartition.maintain(Repo, [[table: "events", column: :inserted_at, interval: :month]])
    end
  end

  test "the supervised process runs maintenance at start" do
    create_events("timestamptz")

    pid =
      start_supervised!(
        {EctoPartition, repo: Repo, tables: [[table: "events", interval: :month, premake: 1]]}
      )

    :sys.get_state(pid)

    assert length(names()) == 2
  end

  test "names longer than 63 bytes are shortened without collisions" do
    Repo.query!("CREATE TABLE #{@long} (at timestamptz NOT NULL) PARTITION BY RANGE (at)")
    table = [table: @long, interval: :month, premake: 2]

    [%{created: created}] = EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    assert length(created) == 3
    assert Enum.all?(created, &(byte_size(&1) <= 63))
    assert Enum.map(EctoPartition.list(Repo, @long), & &1.name) == created
  end

  test "table names are quoted" do
    Repo.query!(
      ~s(CREATE TABLE "my ""events""" (at timestamptz NOT NULL\) PARTITION BY RANGE (at\))
    )

    table = [table: ~s(my "events"), interval: :month, premake: 0, retention: {1, :month}]
    EctoPartition.maintain(Repo, [table], now: ~U[2026-11-26 10:00:00Z])

    # Names are returned the way Postgres prints them, like list/2 does.
    assert [%{created: [~s("my ""events""_p2027_01")], dropped: [~s("my ""events""_p2026_11")]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2027-01-05 10:00:00Z])
  end

  test "the lock is per table, not per spelling of its name" do
    create_events("timestamptz")

    results =
      ["events", "public.events", "events", "public.events"]
      |> Enum.map(fn name ->
        Task.async(fn ->
          EctoPartition.maintain(Repo, [[table: name, interval: :day, premake: 30]])
        end)
      end)
      |> Enum.flat_map(&Task.await/1)

    assert results |> Enum.flat_map(& &1.created) |> length() == 31
  end

  test "now in another time zone is converted to UTC" do
    create_events("timestamptz")

    # 2027-01-01 08:00 in Tokyo is still 2026-12-31 in UTC.
    tokyo = %DateTime{
      year: 2027,
      month: 1,
      day: 1,
      hour: 8,
      minute: 0,
      second: 0,
      microsecond: {0, 0},
      time_zone: "Asia/Tokyo",
      zone_abbr: "JST",
      utc_offset: 9 * 3600,
      std_offset: 0
    }

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]], now: tokyo)
    assert names() == ["events_p2026_12"]
  end

  test "a table that is not partitioned raises ArgumentError" do
    Repo.query!("CREATE TABLE plain (at timestamptz)")

    assert_raise ArgumentError, ~r/plain is not a range-partitioned table/, fn ->
      EctoPartition.maintain(Repo, [[table: "plain", interval: :month]])
    end
  end

  test "lock_timeout does not leak into a surrounding transaction" do
    create_events("timestamptz")

    {:ok, value} =
      Repo.transaction(fn ->
        EctoPartition.maintain(Repo, [[table: "events", interval: :month]])
        Repo.query!("SHOW lock_timeout").rows
      end)

    assert value == [["0"]]
  end

  test "the process keeps maintaining other tables when one fails" do
    create_events("timestamptz")

    tables = [
      [table: "missing", interval: :month],
      [table: "events", interval: :month, premake: 0]
    ]

    capture_log(fn ->
      pid = start_supervised!({EctoPartition, repo: Repo, tables: tables})
      :sys.get_state(pid)
    end)

    assert length(names()) == 1
  end

  test "a period with rows in the DEFAULT partition is skipped, the rest is done" do
    create_events("timestamptz")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events VALUES (1, '2027-01-15 00:00:00+00')")
    table = [table: "events", interval: :month, premake: 2]

    log =
      capture_log(fn ->
        # batch_size: 1 so the skipped period spans several batches.
        assert [%{created: ["events_p2026_12", "events_p2027_02"], skipped: ["events_p2027_01"]}] =
                 EctoPartition.maintain(Repo, [table],
                   now: ~U[2026-12-26 10:00:00Z],
                   batch_size: 1
                 )
      end)

    assert log =~ "events_default has rows in [2027-01-01, 2027-02-01)"
    assert length(String.split(log, "skipped events_p2027_01")) == 2
  end

  test "split_default moves a period out of the DEFAULT partition" do
    # Partitioned tables can have identity columns from Postgres 17.
    %{rows: [[version]]} = Repo.query!("SELECT current_setting('server_version_num')::int")
    id = if version >= 170_000, do: "bigint GENERATED ALWAYS AS IDENTITY", else: "bigserial"
    day = "date GENERATED ALWAYS AS ((at AT TIME ZONE 'UTC')::date) STORED"

    Repo.query!(
      "CREATE TABLE events (id #{id}, at timestamptz NOT NULL, day #{day}) PARTITION BY RANGE (at)"
    )

    # Columns in another order than the parent's.
    Repo.query!(
      "CREATE TABLE events_default (at timestamptz NOT NULL, day #{day}, id bigint NOT NULL)"
    )

    Repo.query!("ALTER TABLE events ATTACH PARTITION events_default DEFAULT")

    Repo.query!(
      "INSERT INTO events (at) VALUES ('2027-01-15 00:00:00+00'), ('2027-01-31 23:59:59+00'), ('2027-02-01 00:00:00+00')"
    )

    table = [table: "events", interval: :month, premake: 2]

    capture_log(fn ->
      assert [%{skipped: ["events_p2027_01", "events_p2027_02"]}] =
               EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])
    end)

    before = Repo.query!("SELECT id, at, day FROM events ORDER BY id").rows
    assert EctoPartition.split_default(Repo, table, ~D[2027-01-20]) == 2

    assert Repo.query!("SELECT id, at, day FROM events ORDER BY id").rows == before
    assert %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM events_p2027_01")
    assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM events_default")
    assert %{rows: [[4]]} = Repo.query!("INSERT INTO events (at) VALUES (now()) RETURNING id")

    assert_raise ArgumentError, ~r/already has a partition overlapping \[2027-01-01/, fn ->
      EctoPartition.split_default(Repo, table, ~D[2027-01-01])
    end

    assert EctoPartition.split_default(Repo, table, ~D[2027-02-01]) == 1

    assert [%{created: [], skipped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])
  end

  test "split_default refuses a table with foreign keys to it or triggers" do
    Repo.query!(
      "CREATE TABLE events (id bigint, at timestamptz NOT NULL, PRIMARY KEY (id, at)) PARTITION BY RANGE (at)"
    )

    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")

    Repo.query!(
      "CREATE TABLE comments (event_id bigint, event_at timestamptz, FOREIGN KEY (event_id, event_at) REFERENCES events ON DELETE CASCADE)"
    )

    Repo.query!("INSERT INTO events VALUES (1, '2027-01-15 00:00:00+00')")
    Repo.query!("INSERT INTO comments VALUES (1, '2027-01-15 00:00:00+00')")
    table = [table: "events", interval: :month]

    assert_raise ArgumentError, ~r/referenced by a foreign key or has triggers/, fn ->
      EctoPartition.split_default(Repo, table, ~D[2027-01-01])
    end

    assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM comments")
    Repo.query!("DROP TABLE comments")

    Repo.query!(
      "CREATE FUNCTION events_noop() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END'"
    )

    Repo.query!(
      "CREATE TRIGGER noop AFTER DELETE ON events FOR EACH ROW EXECUTE FUNCTION events_noop()"
    )

    assert_raise ArgumentError, ~r/has triggers/, fn ->
      EctoPartition.split_default(Repo, table, ~D[2027-01-01])
    end
  after
    Repo.query!("DROP TABLE IF EXISTS comments")
    Repo.query!("DROP FUNCTION IF EXISTS events_noop CASCADE")
  end

  test "split_default with integer ranges" do
    Repo.query!("CREATE TABLE events (id bigint NOT NULL) PARTITION BY RANGE (id)")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events SELECT generate_series(1, 2500)")
    table = [table: "events", interval: {:integer, 1000}]

    assert EctoPartition.split_default(Repo, table, 1500) == 1000

    assert %{from: 1000, to: 2000} =
             Enum.find(EctoPartition.list(Repo, "events"), &(&1.name == "events_p1000"))

    assert_raise ArgumentError, ~r/period must be a Date/, fn ->
      EctoPartition.split_default(Repo, table, ~D[2027-01-01])
    end
  end

  test "split_default needs a DEFAULT partition" do
    create_events("timestamptz")

    assert_raise ArgumentError, ~r/events has no DEFAULT partition/, fn ->
      EctoPartition.split_default(Repo, [table: "events", interval: :month], ~D[2027-01-01])
    end
  end

  # Makes this process use a repo whose queries time out after 500 ms.
  defp short_timeout_repo do
    start_supervised!({Repo, name: :short_timeout, timeout: 500, pool_size: 2})
    Repo.put_dynamic_repo(:short_timeout)
  end

  # Holds a transaction open for a second after running sql.
  defp hold(sql) do
    parent = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          Enum.each(List.wrap(sql), &Repo.query!/1)
          send(parent, :holding)
          Process.sleep(1000)
        end)
      end)

    assert_receive :holding
    task
  end

  test "without :timeout the repo's timeout applies, with it the given one" do
    create_events("timestamptz")
    table = [table: "events", interval: :month, premake: 0]
    hold("SELECT pg_advisory_xact_lock(hashtext('ecto_partition'), 'events'::regclass::oid::int)")
    short_timeout_repo()

    # The pool cancels the waiting query, or drops the connection.
    capture_log(fn ->
      assert %error{} = catch_error(EctoPartition.maintain(Repo, [table]))
      assert error in [Postgrex.Error, DBConnection.ConnectionError]
    end)

    # The other node still holds the lock for about half a second.
    assert [%{created: [_]}] = EctoPartition.maintain(Repo, [table], timeout: 5_000)
  end

  test ":timeout ends a run stuck in before_drop and frees the lock" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 1]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    table = [table: "events", interval: :month, premake: 0, retention: {1, :month}]
    hook = fn _repo, _p -> Process.sleep(600) end

    capture_log(fn ->
      assert_raise DBConnection.ConnectionError, fn ->
        EctoPartition.maintain(Repo, [Keyword.put(table, :before_drop, hook)],
          now: ~U[2026-03-01 00:00:00Z],
          timeout: 200
        )
      end
    end)

    assert [%{dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-03-01 00:00:00Z], timeout: 1_000)
  end

  test ":timeout covers a concurrent detach waiting for queries" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    hold("SELECT count(*) FROM events")
    short_timeout_repo()

    assert [%{dropped: ["events_p2026_01"]}] =
             EctoPartition.maintain(Repo, [detach_concurrently()],
               now: ~U[2026-03-01 00:00:00Z],
               lock_timeout: 0,
               timeout: 5_000
             )
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01")
  end

  test "with :detach_concurrently each partition gets the whole :timeout" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 3]],
      now: ~U[2026-01-10 00:00:00Z]
    )

    # One partition fits in the timeout, the three together do not.
    hook = fn _repo, _p -> Process.sleep(300) end

    assert [%{dropped: ["events_p2026_01", "events_p2026_02", "events_p2026_03"]}] =
             EctoPartition.maintain(Repo, [detach_concurrently(before_drop: hook)],
               now: ~U[2026-05-01 00:00:00Z],
               timeout: 600
             )
  after
    Repo.query!("DROP TABLE IF EXISTS events_p2026_01, events_p2026_02, events_p2026_03")
  end

  test ":timeout covers split_default waiting for queries" do
    create_events("timestamptz")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events VALUES (1, '2027-01-15 00:00:00+00')")
    hold("SELECT count(*) FROM events")
    short_timeout_repo()

    assert EctoPartition.split_default(Repo, [table: "events", interval: :month], ~D[2027-01-01],
             lock_timeout: 0,
             timeout: 5_000
           ) == 1
  end

  test "telemetry events" do
    create_events("timestamptz")

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:ecto_partition, :maintain, :stop],
        [:ecto_partition, :maintain, :exception]
      ])

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]],
      now: ~U[2026-12-26 10:00:00Z]
    )

    assert_received {[:ecto_partition, :maintain, :stop], ^ref, %{duration: _},
                     %{
                       repo: Repo,
                       table: "events",
                       created: ["events_p2026_12"],
                       dropped: [],
                       skipped: []
                     }}

    assert_raise Postgrex.Error, fn ->
      EctoPartition.maintain(Repo, [[table: "missing", interval: :month]])
    end

    assert_received {[:ecto_partition, :maintain, :exception], ^ref, _,
                     %{table: "missing", kind: :error}}
  end

  test "backfill fills gaps inside the retention window" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 0]],
      now: ~U[2026-09-10 00:00:00Z]
    )

    # Cutoff is 2026-09-26, so September is kept, October and November are filled.
    table = [
      table: "events",
      interval: :month,
      premake: 1,
      retention: {3, :month},
      backfill: true
    ]

    assert [%{created: created, dropped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])

    assert created == ["events_p2026_10", "events_p2026_11", "events_p2026_12", "events_p2027_01"]

    assert [%{created: [], dropped: []}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])
  end

  test "many changes are split into transactions of at most :batch_size" do
    create_events("timestamptz")

    xacts = fn ->
      Repo.query!(
        "SELECT count(DISTINCT c.xmin::text) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid WHERE i.inhparent = 'events'::regclass"
      ).rows
    end

    table = [table: "events", interval: :day, premake: 7]

    [%{created: created}] =
      EctoPartition.maintain(Repo, [table], now: ~U[2026-12-01 10:00:00Z], batch_size: 3)

    assert length(created) == 8
    assert xacts.() == [[3]]

    table = [table: "events", interval: :day, premake: 0, retention: {1, :day}]

    [%{created: ["events_p2026_12_09"], dropped: dropped}] =
      EctoPartition.maintain(Repo, [table], now: ~U[2026-12-09 10:00:00Z], batch_size: 3)

    assert dropped == Enum.map(1..7, &"events_p2026_12_0#{&1}")
    assert names() == ["events_p2026_12_08", "events_p2026_12_09"]
  end

  test "backfill needs retention" do
    assert_raise ArgumentError, ~r/:backfill/, fn ->
      EctoPartition.maintain(Repo, [[table: "events", interval: :month, backfill: true]])
    end
  end

  test "a partition key that is an expression" do
    Repo.query!(
      "CREATE TABLE events (id bigint, at timestamptz NOT NULL) PARTITION BY RANGE ((at AT TIME ZONE 'UTC'))"
    )

    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events VALUES (1, '2027-01-15 00:00:00+00')")
    table = [table: "events", interval: :month, premake: 1]

    capture_log(fn ->
      assert [%{created: ["events_p2026_12"], skipped: ["events_p2027_01"]}] =
               EctoPartition.maintain(Repo, [table], now: ~U[2026-12-26 10:00:00Z])
    end)
  end

  @tag :tmp_dir
  test "mix ecto_partition.gen.migration writes a migration that runs", %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    args = ~w(events --interval week --premake 2 -r #{inspect(Repo)} --migrations-path #{dir})

    [file] = Mix.Tasks.EctoPartition.Gen.Migration.run(args)
    assert Path.basename(file) =~ ~r/^\d{14}_create_events\.exs$/

    assert [_version] = Ecto.Migrator.run(Repo, dir, :up, all: true, log: false)

    assert length(names()) == 3
    Repo.query!("INSERT INTO events (inserted_at) VALUES (now())")

    Ecto.Migrator.run(Repo, dir, :down, all: true, log: false)
    assert {:error, _} = Repo.query("SELECT 1 FROM events")

    assert_raise Mix.Error, ~r/already a migration/, fn ->
      Mix.Tasks.EctoPartition.Gen.Migration.run(args)
    end
  end

  @tag :tmp_dir
  test "mix ecto_partition.gen.migration --type sets the column type", %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    for {type, pg_type} <- [
          {"utc_datetime", "timestamp(0) without time zone"},
          {"naive_datetime", "timestamp(0) without time zone"},
          {"naive_datetime_usec", "timestamp without time zone"},
          {"date", "date"}
        ] do
      path = Path.join(dir, type)
      args = ["events", "--type", type, "-r", inspect(Repo), "--migrations-path", path]
      [file] = Mix.Tasks.EctoPartition.Gen.Migration.run(args)
      assert File.read!(file) =~ "add :inserted_at, :#{type}, primary_key: true"

      Ecto.Migrator.run(Repo, path, :up, all: true, log: false)

      assert %{rows: [[^pg_type]]} =
               Repo.query!(
                 "SELECT format_type(atttypid, atttypmod) FROM pg_attribute " <>
                   "WHERE attrelid = 'events'::regclass AND attname = 'inserted_at'"
               )

      Repo.query!("INSERT INTO events (inserted_at) VALUES (now() AT TIME ZONE 'UTC')")
      Ecto.Migrator.run(Repo, path, :down, all: true, log: false)
    end

    path = Path.join(dir, "uuid")
    args = ["events", "--type", "uuid", "-r", inspect(Repo), "--migrations-path", path]
    [file] = Mix.Tasks.EctoPartition.Gen.Migration.run(args)
    refute File.read!(file) =~ "bigserial"

    Ecto.Migrator.run(Repo, path, :up, all: true, log: false)
    Repo.query!("INSERT INTO events (id) VALUES ('#{uuid7(DateTime.utc_now())}')")
    Ecto.Migrator.run(Repo, path, :down, all: true, log: false)

    assert_raise Mix.Error, ~r/--type must be one of/, fn ->
      Mix.Tasks.EctoPartition.Gen.Migration.run(["events", "--type", "string"])
    end
  end

  test "mix ecto_partition.status" do
    create_events("timestamptz")
    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 1]],
      now: ~U[2026-12-26 10:00:00Z]
    )

    output =
      capture_io(fn ->
        Status.run(["-r", inspect(Repo), "events"])
      end)

    assert output =~ "events (3 partitions, bounds in UTC)"
    assert output =~ ~r/events_default\s+DEFAULT\s+\d+ \w+/
    assert output =~ ~r/events_p2027_01\s+2027-01-01 00:00\s+2027-02-01 00:00\s+\d+ \w+/
  end

  describe "check" do
    @now ~U[2026-12-26 10:00:00Z]

    defp problems(opts \\ []),
      do: EctoPartition.check(Repo, "events", Keyword.put_new(opts, :now, @now))

    test "the current partition and the ones after it" do
      create_events("timestamptz")
      assert problems() == ["no partition for 2026-12-26 10:00:00Z"]

      EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]], now: @now)
      assert problems() == []
      assert problems(premake: 2) == []
      assert problems(premake: 3) == ["2 partitions ready after the current one, expected 3"]

      # Maintenance stopped: the last partition starts, then ends.
      assert problems(now: ~U[2027-02-01 00:00:00Z], premake: 0) == []

      assert problems(now: ~U[2027-02-01 00:00:00Z]) ==
               ["0 partitions ready after the current one, expected 1"]

      assert problems(now: ~U[2027-03-01 00:00:00Z]) == ["no partition for 2027-03-01 00:00:00Z"]

      # Later partitions don't make up for a gap.
      Repo.query!("DROP TABLE events_p2027_01")
      assert problems() == ["0 partitions ready after the current one, expected 1"]
    end

    test "a partition up to MAXVALUE" do
      create_events("timestamptz")

      Repo.query!(
        "CREATE TABLE events_old PARTITION OF events FOR VALUES FROM (MINVALUE) TO (MAXVALUE)"
      )

      assert problems(premake: 5) == []
    end

    test "integer ranges follow the largest key" do
      Repo.query!("CREATE TABLE events (id bigint) PARTITION BY RANGE (id)")
      table = [table: "events", interval: {:integer, 100}, premake: 1]
      EctoPartition.maintain(Repo, [table])
      assert problems() == []

      Repo.query!("INSERT INTO events VALUES (150)")
      assert problems() == ["0 partitions ready after the current one, expected 1"]
    end

    test "rows in the default partition" do
      create_events("timestamptz")
      Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
      EctoPartition.maintain(Repo, [[table: "events", interval: :month]], now: @now)
      assert problems() == []

      Repo.query!("INSERT INTO events VALUES (1, '2000-01-01')")
      assert problems() == ["default partition events_default has rows"]
    end

    test "a detach pending partition doesn't count as ready" do
      create_events("timestamptz")
      EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 1]], now: @now)
      leave_pending("events_p2027_01")

      assert problems() == [
               "0 partitions ready after the current one, expected 1",
               "events_p2027_01 is detach pending"
             ]
    after
      Repo.query!("DROP TABLE IF EXISTS events_p2027_01")
    end

    test "refuses tables it can't judge" do
      Repo.query!("CREATE TABLE plain (id int)")

      assert_raise ArgumentError, ~r/not a range-partitioned/, fn ->
        EctoPartition.check(Repo, "plain")
      end

      Repo.query!("CREATE TABLE events (a int, b int) PARTITION BY RANGE (a, b)")
      assert_raise ArgumentError, ~r/more than one column/, fn -> problems() end
      assert_raise ArgumentError, ~r/:premake/, fn -> problems(premake: -1) end
    end

    test "mix ecto_partition.status --check" do
      create_events("timestamptz")
      args = ["-r", inspect(Repo), "--check"]

      errors =
        capture_io(:stderr, fn ->
          capture_io(fn ->
            assert_raise Mix.Error, ~r/need attention/, fn -> Status.run(args) end
          end)
        end)

      assert errors =~ "events: no partition for "

      EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]])
      output = capture_io(fn -> Status.run(args ++ ["--premake", "2", "events"]) end)
      assert output =~ "events (3 partitions"

      assert_raise Mix.Error, ~r/needs --check/, fn -> Status.run(["--premake", "2"]) end
    end

    test "mix ecto_partition.status finds tables whose names need quotes" do
      Repo.query!(~s|CREATE TABLE "my ""events""" (at date) PARTITION BY RANGE (at)|)
      output = capture_io(fn -> Status.run(["-r", inspect(Repo)]) end)
      assert output =~ ~s(my "events" (0 partitions)
    end
  end

  defmodule Archive do
    # The README example.
    alias Ecto.Adapters.SQL

    def save(repo, partition, dir) do
      path = Path.join(dir, partition.name <> ".csv")

      repo
      |> SQL.stream("COPY #{partition.name} TO STDOUT WITH (FORMAT csv, HEADER)")
      |> Stream.flat_map(& &1.rows)
      |> Stream.into(File.stream!(path))
      |> Stream.run()

      :ok
    end
  end

  @tag :tmp_dir
  test "before_drop archives partitions before they are dropped", %{tmp_dir: dir} do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :month, premake: 2]],
      now: ~U[2026-09-10 00:00:00Z]
    )

    Repo.query!(
      "INSERT INTO events VALUES (1, '2026-09-15 00:00:00+00'), (2, '2026-10-15 00:00:00+00')"
    )

    table = [
      table: "events",
      interval: :month,
      premake: 0,
      retention: {1, :month},
      before_drop: {Archive, :save, [dir]}
    ]

    assert [%{dropped: ["events_p2026_09", "events_p2026_10"]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2026-12-10 00:00:00Z])

    assert File.read!(Path.join(dir, "events_p2026_09.csv")) ==
             "id,at\n1,2026-09-15 02:00:00+02\n"
  end

  test "a partition is kept when before_drop does not return :ok" do
    create_events("timestamptz")

    EctoPartition.maintain(Repo, [[table: "events", interval: :day, premake: 4]],
      now: ~U[2026-12-01 00:00:00Z]
    )

    hook = fn _repo, p ->
      if p.name == "events_p2026_12_02", do: {:error, :upload_failed}, else: :ok
    end

    table = [table: "events", interval: :day, premake: 0, retention: {1, :day}, before_drop: hook]

    log =
      capture_log(fn ->
        assert [%{dropped: dropped, skipped: ["events_p2026_12_02"]}] =
                 EctoPartition.maintain(Repo, [table],
                   now: ~U[2026-12-06 00:00:00Z],
                   batch_size: 1
                 )

        assert dropped == ["events_p2026_12_01", "events_p2026_12_03", "events_p2026_12_04"]
      end)

    assert log =~ "kept events_p2026_12_02: before_drop returned {:error, :upload_failed}"
    assert names() == ["events_p2026_12_02", "events_p2026_12_05", "events_p2026_12_06"]
  end

  test "the guide for converting an existing table works" do
    Repo.query!(
      "CREATE TABLE events (id bigserial PRIMARY KEY, name text, inserted_at timestamp(0) NOT NULL)"
    )

    Repo.query!("CREATE INDEX events_inserted_at_index ON events (inserted_at)")

    Repo.query!(
      "INSERT INTO events (name, inserted_at) SELECT 'e', '2026-06-01'::timestamp + g * interval '1 hour' FROM generate_series(1, 1000) g"
    )

    # Compile the migrations exactly as they are written in the guide.
    ~r/```elixir\n(.*?)```/s
    |> Regex.scan(File.read!("guides/converting-a-table.md"), capture: :all_but_first)
    |> Enum.each(fn [code] -> Code.compile_string(code) end)

    Repo.query("DELETE FROM schema_migrations WHERE version IN (1001, 1002)")

    assert :ok =
             Ecto.Migrator.up(Repo, 1001, MyApp.Repo.Migrations.PrepareEventsForPartitioning,
               log: false
             )

    assert :ok = Ecto.Migrator.up(Repo, 1002, MyApp.Repo.Migrations.PartitionEvents, log: false)

    assert %{from: nil, to: ~U[2027-01-01 00:00:00.000000Z]} =
             hd(EctoPartition.list(Repo, "events"))

    assert %{rows: [[1000]]} = Repo.query!("SELECT count(*) FROM events")
    Repo.query!("INSERT INTO events (name, inserted_at) VALUES ('new', '2026-12-30')")

    # Indexes were reused, not duplicated.
    assert %{rows: [[2]]} =
             Repo.query!("SELECT count(*) FROM pg_index WHERE indrelid = 'events_old'::regclass")

    # Retention can drop the old table later.
    table = [table: "events", interval: :month, premake: 0, retention: {1, :month}]

    assert [%{dropped: ["events_old" | _]}] =
             EctoPartition.maintain(Repo, [table], now: ~U[2027-03-10 00:00:00Z])

    Repo.query!("INSERT INTO events (name, inserted_at) VALUES ('later', '2027-03-11')")
  after
    Repo.query("DELETE FROM schema_migrations WHERE version IN (1001, 1002)")
  end

  defmodule CreateEvents do
    use Ecto.Migration

    # The README example.
    def up do
      create table(:events, primary_key: false, options: "PARTITION BY RANGE (inserted_at)") do
        add(:id, :bigserial, primary_key: true)
        add(:name, :string, null: false)
        add(:inserted_at, :utc_datetime_usec, primary_key: true)
      end

      flush()

      EctoPartition.maintain(repo(), [
        [table: "events", column: :inserted_at, interval: :month, premake: 3]
      ])
    end

    def down, do: drop(table(:events))
  end

  test "partitions can be created in the migration that creates the table" do
    Repo.query("DELETE FROM schema_migrations WHERE version = 1")
    assert :ok = Ecto.Migrator.up(Repo, 1, CreateEvents, log: false)
    assert length(names()) == 4
    Repo.query!("INSERT INTO events (name, inserted_at) VALUES ('signup', now())")

    assert :ok = Ecto.Migrator.down(Repo, 1, CreateEvents, log: false)
    assert {:error, _} = Repo.query("SELECT 1 FROM events")
  after
    Repo.query("DELETE FROM schema_migrations WHERE version = 1")
  end
end
