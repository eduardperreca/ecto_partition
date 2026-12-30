defmodule Mix.Tasks.EctoPartition.Gen.ConvertTest do
  use ExUnit.Case

  alias EctoPartition.TestRepo, as: Repo
  alias Mix.Tasks.EctoPartition.Gen.Convert

  @moduletag :tmp_dir
  @cleanup "DROP SCHEMA IF EXISTS conv CASCADE"

  setup do
    Mix.shell(Mix.Shell.Process)
    Repo.query!(@cleanup)
    Repo.query!("CREATE SCHEMA conv")

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      Repo.query!(@cleanup)
    end)
  end

  defp convert(table, dir, args \\ []) do
    Convert.run([table, "-r", inspect(Repo), "--migrations-path", dir] ++ args)
  end

  # With the prefix, schema_migrations goes away with the schema.
  defp migrate(dir, direction, opts) do
    Ecto.Migrator.run(Repo, dir, direction, opts ++ [log: false, prefix: "conv"])
  end

  defp rows(sql), do: Repo.query!(sql).rows

  # A period start that is always in the future.
  defp split, do: Date.utc_today() |> Date.beginning_of_month() |> Date.shift(month: 2)

  test "converts a table with everything it supports", %{tmp_dir: dir} do
    Repo.query!("CREATE TABLE conv.users (id int PRIMARY KEY)")
    Repo.query!("INSERT INTO conv.users VALUES (1)")

    # "order" is a reserved word.
    Repo.query!("""
    CREATE TABLE conv.order (
      id bigserial PRIMARY KEY, inserted_at timestamp(0) NOT NULL DEFAULT now(),
      name text NOT NULL DEFAULT 'a "b" \\ #' CONSTRAINT name_ok CHECK (name <> ''),
      size int GENERATED ALWAYS AS (length(name)) STORED,
      user_id int CONSTRAINT "User" REFERENCES conv.users ON DELETE CASCADE,
      CONSTRAINT once UNIQUE (name, inserted_at)
    )
    """)

    Repo.query!("CREATE INDEX order_inserted_at_index ON conv.order (inserted_at)")
    Repo.query!(~S[CREATE INDEX "Odd.name" ON conv.order (lower(name)) WHERE name <> '"""'])

    Repo.query!("GRANT SELECT ON conv.order TO PUBLIC")

    Repo.query!(
      "INSERT INTO conv.order (inserted_at, name, user_id) SELECT now() - g * interval '1 hour', g, 1 FROM generate_series(1, 500) g"
    )

    built = fn ->
      rows("SELECT indexrelid, indrelid FROM pg_index WHERE indrelid = 'conv.order'::regclass")
    end

    before = built.()

    assert [prepare, switch] = convert("conv.order", dir, ["--split", to_string(split())])
    assert Path.basename(prepare) =~ "_prepare_order_for_partitioning.exs"
    assert Path.basename(switch) =~ "_partition_order.exs"
    migrate(dir, :up, all: true)

    assert [%{name: "conv.order_old", from: nil, to: to}, %{from: to} | rest] =
             EctoPartition.list(Repo, "conv.order")

    assert DateTime.to_date(to) == split()
    assert length(rest) == 3

    # The old rows are there, new ones go on with the same sequence, before
    # and after the split.
    assert [[500]] = rows("SELECT count(*) FROM conv.order")

    assert [["conv.order_old", 501, 9]] =
             rows(
               "INSERT INTO conv.order (user_id) VALUES (1) RETURNING tableoid::regclass::text, id, size"
             )

    Repo.query!("INSERT INTO conv.order (inserted_at) VALUES ('#{split()}')")

    # Every index but the primary key's is the one from before, once.
    old =
      rows(
        "SELECT indexrelid, indrelid FROM pg_index WHERE indrelid = 'conv.order_old'::regclass"
      )

    assert length(old) == length(before)
    assert length(before -- old) == 1

    assert [["Odd.name"], ["once"], ["order_inserted_at_index"], ["order_pkey"]] =
             rows(
               "SELECT relname FROM pg_index JOIN pg_class c ON c.oid = indexrelid WHERE indrelid = 'conv.order'::regclass AND indisvalid ORDER BY relname COLLATE \"C\""
             )

    # Constraints, on the new table and once on the old one.
    constraints = fn table ->
      rows(
        "SELECT contype::text, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = '#{table}'::regclass AND contype <> 'n' ORDER BY 1, 2"
      )
    end

    assert [
             ["c", "CHECK ((name <> ''::text))"],
             ["f", "FOREIGN KEY (user_id) REFERENCES conv.users(id) ON DELETE CASCADE"],
             ["p", "PRIMARY KEY (id, inserted_at)"],
             ["u", "UNIQUE (name, inserted_at)"]
           ] = constraints.("conv.order")

    assert constraints.("conv.order_old") == constraints.("conv.order")
    assert [[true]] = rows("SELECT has_table_privilege('public', 'conv.order', 'SELECT')")

    # The old table can go without taking the sequence with it.
    Repo.query!("DROP TABLE conv.order_old")
    Repo.query!("INSERT INTO conv.order (inserted_at, name) VALUES ('#{split()}', 'b')")
  end

  test "keeps a primary key that has the column, on a date column", %{tmp_dir: dir} do
    Repo.query!("CREATE TABLE conv.days (day date, n int, PRIMARY KEY (n, day))")
    Repo.query!("INSERT INTO conv.days VALUES (now(), 1)")
    [index] = rows("SELECT indexrelid FROM pg_index WHERE indrelid = 'conv.days'::regclass")

    files = convert("conv.days", dir, ["--column", "day", "--interval", "week", "--premake", "0"])
    refute Enum.any?(files, &(File.read!(&1) =~ "CREATE UNIQUE INDEX"))
    migrate(dir, :up, all: true)

    assert [%{name: "conv.days_old"}, %{from: from}] = EctoPartition.list(Repo, "conv.days")
    assert Date.day_of_week(from) == 1
    assert Date.diff(DateTime.to_date(from), Date.utc_today()) in 7..13

    assert [^index] =
             rows("SELECT indexrelid FROM pg_index WHERE indrelid = 'conv.days_old'::regclass")
  end

  test "the first migration can be rolled back", %{tmp_dir: dir} do
    Repo.query!(
      "CREATE TABLE conv.events (id bigserial PRIMARY KEY, inserted_at timestamptz NOT NULL)"
    )

    describe = fn ->
      rows(
        "SELECT conname FROM pg_constraint WHERE conrelid = 'conv.events'::regclass ORDER BY 1"
      )
    end

    before = describe.()
    convert("conv.events", dir)

    migrate(dir, :up, step: 1)
    assert describe.() != before
    migrate(dir, :down, step: 1)
    assert describe.() == before
    assert [[1]] = rows("SELECT count(*) FROM pg_index WHERE indrelid = 'conv.events'::regclass")
  end

  test "lists everything that is in the way and writes nothing", %{tmp_dir: dir} do
    for sql <- [
          "CREATE TABLE conv.events (id int PRIMARY KEY, number int GENERATED ALWAYS AS IDENTITY, inserted_at timestamptz NOT NULL, name text UNIQUE, CONSTRAINT ex EXCLUDE (id WITH =))",
          "CREATE TABLE conv.refs (event_id int CONSTRAINT refs_fk REFERENCES conv.events)",
          "CREATE VIEW conv.recent AS SELECT id FROM conv.events",
          "CREATE TRIGGER keep BEFORE UPDATE ON conv.events FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()",
          "ALTER TABLE conv.events ENABLE ROW LEVEL SECURITY",
          "ALTER TABLE conv.events ADD CONSTRAINT later CHECK (id > 0) NOT VALID",
          "GRANT SELECT (id) ON conv.events TO PUBLIC",
          "CREATE TABLE conv.events_old (id int)"
        ],
        do: Repo.query!(sql)

    message = assert_raise(Mix.Error, fn -> convert("conv.events", dir) end).message

    for part <- [
          "refs_fk on conv.refs",
          "partition column: conv.events_name_key",
          "exclusion constraints are not supported: ex",
          "identity columns are not supported: number",
          "old table: keep",
          "conv.recent",
          "row level security",
          "validate them first: later",
          "single columns, which would stay on the old table: id",
          "already a table events_old"
        ],
        do: assert(message =~ part)

    assert File.ls!(dir) == []
  end

  test "refuses bad arguments", %{tmp_dir: dir} do
    Repo.query!("CREATE TABLE conv.events (id int PRIMARY KEY, name text, at date)")

    for {args, message} <- [
          {["--column", "nope"], ~r/no column nope/},
          {["--column", "name"], ~r/must be a timestamp or a date/},
          {["--column", "at"], ~r/can be NULL/},
          {["--interval", "hour"], ~r/--interval must be/},
          {["--split", "2099-01-02"], ~r/first day of a month/},
          {["--split", "2020-01-01"], ~r/in the future/}
        ],
        do: assert_raise(Mix.Error, message, fn -> convert("conv.events", dir, args) end)

    assert_raise Mix.Error, ~r/no table conv.missing/, fn -> convert("conv.missing", dir) end
  end
end
