defmodule Mix.Tasks.EctoPartition.Gen.Convert do
  @shortdoc "Generates the migrations that partition an existing table"

  @moduledoc """
  Generates the two migrations of
  [Converting an existing table](converting-a-table.md) for one of your tables.

      mix ecto_partition.gen.convert events
      mix ecto_partition.gen.convert events --column inserted_at --interval month --split 2027-02-01

  The first migration prepares the table without blocking writes. The second
  renames it to `events_old` and makes it the first partition of a new
  `events`, in one short transaction that copies no rows.

  It only reads the database and writes the two files. Read them before
  running them, and try them on a copy of production first. Then add the table
  to your `EctoPartition` child spec in the same deploy.

  The migrations are written for the table as it is in the database the task
  connects to, usually your development one. An index or a foreign key that
  exists only in production is not in them.

  It stops, and says why, when the table needs a decision first: other tables
  reference it, a unique index lacks the partition column, or it has triggers,
  views, policies or anything else that would not follow it to the new table.

  ## Options

    * `--column` - the partition column, a `NOT NULL` timestamp or date.
      Default `inserted_at`.
    * `--interval` - `day`, `week`, `month` or `year`. Default `month`.
    * `--split` - where the old table ends and the new partitions begin: a
      date that starts a period. Every existing row must be before it, and both
      migrations must run before it. Default: the first period that starts at
      least 7 days from now.
    * `--premake` - periods to create after the split one. Default `3`.
    * `-r`, `--repo` - the repo. Default: the app's `:ecto_repos`.
    * `--migrations-path` - where to write the files. Default: the repo's
      `priv/repo/migrations`.
  """

  use Mix.Task

  import Mix.Generator

  @switches [
    column: :string,
    interval: :string,
    split: :string,
    premake: :integer,
    repo: [:string, :keep],
    migrations_path: :string
  ]

  @intervals %{"day" => :day, "week" => :week, "month" => :month, "year" => :year}

  @impl true
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches, aliases: [r: :repo])

    name =
      case positional do
        [name] -> name
        _ -> Mix.raise("expected the table name, e.g. mix ecto_partition.gen.convert events")
      end

    c = config(name, opts)
    Mix.Task.run("app.config")

    Enum.flat_map(Mix.Ecto.parse_repo(args), fn repo ->
      Mix.Ecto.ensure_repo(repo, args)
      path = opts[:migrations_path] || Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
      {:ok, table, _} = Ecto.Migrator.with_repo(repo, &read(&1, name, c.column))
      write(repo, path, Map.put(c, :table, table))
    end)
  end

  defp config(name, opts) do
    column = opts[:column] || "inserted_at"
    premake = opts[:premake] || 3
    interval = @intervals[opts[:interval] || "month"]

    unless name =~ ~r/^([a-z_][a-z0-9_]*\.)?[a-z_][a-z0-9_]*$/ and
             column =~ ~r/^[a-z_][a-z0-9_]*$/,
           do: Mix.raise("the table and the column must be plain lowercase identifiers")

    unless interval, do: Mix.raise("--interval must be day, week, month or year")
    if premake < 0, do: Mix.raise("--premake must be 0 or more")

    %{
      name: name,
      column: column,
      interval: interval,
      split: split(opts[:split], interval),
      premake: premake
    }
  end

  defp split(nil, interval),
    do: Date.utc_today() |> Date.add(7) |> EctoPartition.next_start(interval)

  defp split(string, interval) do
    date =
      case Date.from_iso8601(string) do
        {:ok, date} -> date
        _ -> Mix.raise("--split must be a date, e.g. 2027-02-01")
      end

    # Otherwise the rest of that period would have no partition.
    if EctoPartition.next_start(date, interval) != date,
      do: Mix.raise("--split must be the first day of a #{interval}")

    if not Date.after?(date, Date.utc_today()), do: Mix.raise("--split must be in the future")
    date
  end

  # Everything the migrations need from the catalog, or Mix.raise.
  defp read(repo, name, column) do
    oid =
      case repo.query!("SELECT to_regclass($1)::oid::bigint", [name]).rows do
        [[nil]] -> Mix.raise("there is no table #{name} in #{inspect(repo)}")
        [[oid]] -> oid
      end

    all = fn sql -> repo.query!(sql, [oid]).rows end
    old = short(base(name) <> "_old")

    attnum = check_column(all, name, column)

    problems =
      for {problem, sql} <- problems(attnum),
          rows = all.(sql),
          rows != [],
          do: "  * " <> String.replace(problem, "$", Enum.map_join(rows, ", ", &hd/1))

    taken =
      repo.query!("SELECT to_regclass($1) IS NOT NULL", [schema(name) <> old]).rows

    problems =
      if taken == [[true]],
        do: ["  * there is already a table #{old}"] ++ problems,
        else: problems

    if problems != [],
      do: Mix.raise("#{name} can't be converted as it is:\n\n" <> Enum.join(problems, "\n"))

    [[pkey, key_columns]] =
      all.("""
      SELECT conname, (SELECT array_agg(attname::text ORDER BY i)
                       FROM unnest(conkey) WITH ORDINALITY AS k(n, i)
                       JOIN pg_attribute ON attrelid = conrelid AND attnum = n)
      FROM pg_constraint WHERE conrelid = $1::bigint::oid AND contype = 'p'
      """)

    %{
      # The words that need quotes as a name.
      keywords:
        List.flatten(repo.query!("SELECT word FROM pg_get_keywords() WHERE catcode <> 'U'").rows),
      old: old,
      pkey: pkey,
      key_columns: key_columns,
      foreign_keys:
        all.("""
        SELECT quote_ident(conname), pg_get_constraintdef(oid) FROM pg_constraint
        WHERE conrelid = $1::bigint::oid AND contype = 'f' ORDER BY conname
        """),
      sequences:
        all.("""
        SELECT d.objid::regclass::text, quote_ident(attname)
        FROM pg_depend d
        JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
        JOIN pg_attribute ON attrelid = d.refobjid AND attnum = d.refobjsubid
        WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass
          AND d.refobjid = $1::bigint::oid AND d.deptype = 'a' ORDER BY attnum
        """),
      # A unique constraint has to be a constraint on the new table too, or
      # Postgres builds its index again instead of using the old one.
      indexes:
        all.("""
        SELECT c.relname, pg_get_indexdef(c.oid), quote_ident(conname), pg_get_constraintdef(k.oid)
        FROM pg_index JOIN pg_class c ON c.oid = indexrelid
        LEFT JOIN pg_constraint k ON conindid = indexrelid AND conrelid = indrelid AND contype = 'u'
        WHERE indrelid = $1::bigint::oid AND NOT indisprimary ORDER BY 1
        """)
    }
  end

  defp check_column(all, name, column) do
    rows =
      all.("""
      SELECT attname, attnum, attnotnull,
             atttypid IN ('timestamptz'::regtype, 'timestamp'::regtype, 'date'::regtype)
      FROM pg_attribute WHERE attrelid = $1::bigint::oid AND attnum > 0 AND NOT attisdropped
      """)

    case Enum.find(rows, &(hd(&1) == column)) do
      nil -> Mix.raise("#{name} has no column #{column}")
      [_, _, _, false] -> Mix.raise("#{column} must be a timestamp or a date")
      [_, _, false, _] -> Mix.raise("#{column} can be NULL: add a NOT NULL constraint first")
      [_, attnum, true, true] -> attnum
    end
  end

  # What would break, or silently stay behind on the old table. Each query
  # returns the names to put in place of the $.
  defp problems(attnum) do
    [
      {"it is not a plain table, or is already part of a partitioned or inherited one",
       """
       SELECT relname FROM pg_class WHERE oid = $1::bigint::oid AND (relkind <> 'r' OR EXISTS
         (SELECT 1 FROM pg_inherits WHERE oid IN (inhrelid, inhparent)))
       """},
      {"it has no primary key",
       """
       SELECT relname FROM pg_class c WHERE oid = $1::bigint::oid AND NOT EXISTS
         (SELECT 1 FROM pg_index WHERE indrelid = c.oid AND indisprimary)
       """},
      {"foreign keys point to it, drop them first: $",
       """
       SELECT conname || ' on ' || conrelid::regclass FROM pg_constraint
       WHERE confrelid = $1::bigint::oid AND contype = 'f'
       """},
      {"these unique indexes would have to include the partition column: $",
       """
       SELECT indexrelid::regclass::text FROM pg_index
       WHERE indrelid = $1::bigint::oid AND indisunique AND NOT indisprimary
         AND NOT #{attnum} = ANY ((indkey::int2[])[0:indnkeyatts - 1])
       """},
      {"these indexes are invalid, rebuild or drop them: $",
       "SELECT indexrelid::regclass::text FROM pg_index WHERE indrelid = $1::bigint::oid AND NOT indisvalid"},
      {"these constraints are NOT VALID, validate them first: $",
       "SELECT conname FROM pg_constraint WHERE conrelid = $1::bigint::oid AND NOT convalidated"},
      {"exclusion constraints are not supported: $",
       "SELECT conname FROM pg_constraint WHERE conrelid = $1::bigint::oid AND contype = 'x'"},
      {"identity columns are not supported: $",
       "SELECT attname FROM pg_attribute WHERE attrelid = $1::bigint::oid AND attidentity <> ''"},
      {"it has grants on single columns, which would stay on the old table: $",
       "SELECT attname FROM pg_attribute WHERE attrelid = $1::bigint::oid AND attacl IS NOT NULL"},
      {"these triggers would stay on the old table: $",
       "SELECT tgname FROM pg_trigger WHERE tgrelid = $1::bigint::oid AND NOT tgisinternal"},
      {"these views would keep reading the old table: $",
       """
       SELECT DISTINCT ev_class::regclass::text FROM pg_depend JOIN pg_rewrite r ON r.oid = objid
       WHERE classid = 'pg_rewrite'::regclass AND refclassid = 'pg_class'::regclass
         AND refobjid = $1::bigint::oid AND ev_class <> refobjid
       """},
      {"its row level security would stay on the old table",
       """
       SELECT relname FROM pg_class c WHERE oid = $1::bigint::oid AND
         (relrowsecurity OR EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = c.oid))
       """},
      {"these publications would keep publishing the old table: $",
       """
       SELECT pubname FROM pg_publication_rel JOIN pg_publication p ON p.oid = prpubid
       WHERE prrelid = $1::bigint::oid
       """}
    ]
  end

  defp write(repo, path, c) do
    base = base(c.name)
    prepare = "prepare_#{base}_for_partitioning"
    switch = "partition_#{base}"

    for name <- [prepare, switch], Path.wildcard(Path.join(path, "*_#{name}.exs")) != [] do
      Mix.raise("there is already a migration named #{name} in #{path}")
    end

    now = DateTime.utc_now()
    {up, down} = prepare_sql(c)

    files = [
      {now, prepare, prepare_template(mod: mod(repo, prepare), up: up, down: down)},
      {DateTime.add(now, 1), switch,
       switch_template(
         mod: mod(repo, switch),
         split: c.split,
         sql: switch_sql(c),
         table: [
           table: c.name,
           column: String.to_atom(c.column),
           interval: c.interval,
           premake: c.premake
         ]
       )}
    ]

    for {time, name, content} <- files do
      file = Path.join(path, Calendar.strftime(time, "%Y%m%d%H%M%S") <> "_#{name}.exs")
      create_file(file, content |> Code.format_string!() |> then(&[&1, "\n"]))
      file
    end
  end

  defp mod(repo, name), do: Module.concat([repo, Migrations, Macro.camelize(name)])

  defp prepare_sql(c) do
    table = qualified(c, base(c.name))
    column = quote_ident(c, c.column)
    check = check_name(c)

    index = [
      {"The new primary key must include the partition column.",
       "CREATE UNIQUE INDEX CONCURRENTLY #{quote_ident(c, key_index(c))} ON #{table} (#{key(c)})"}
    ]

    checks = [
      {"Lets ATTACH PARTITION skip scanning the table. NOT VALID is instant; VALIDATE scans the table but does not block reads or writes. It fails if a row is not before the split.",
       "ALTER TABLE #{table} ADD CONSTRAINT #{check} CHECK (#{column} IS NOT NULL AND #{column} < #{bound(c)}) NOT VALID"},
      {nil, "ALTER TABLE #{table} VALIDATE CONSTRAINT #{check}"}
    ]

    drop_check = [{nil, "ALTER TABLE #{table} DROP CONSTRAINT #{check}"}]
    drop_index = [{nil, "DROP INDEX #{qualified(c, key_index(c))}"}]

    if new_key?(c),
      do: {index ++ checks, drop_check ++ drop_index},
      else: {checks, drop_check}
  end

  defp switch_sql(%{table: t} = c) do
    table = qualified(c, base(c.name))
    old = qualified(c, t.old)
    old_pkey = quote_ident(c, short(t.old <> "_pkey"))
    pkey = quote_ident(c, t.pkey)

    old_key =
      if new_key?(c),
        do: [
          {nil, "ALTER TABLE #{old} DROP CONSTRAINT #{pkey}"},
          {nil,
           "ALTER TABLE #{old} ADD CONSTRAINT #{old_pkey} PRIMARY KEY USING INDEX #{quote_ident(c, key_index(c))}"}
        ],
        else: [{nil, "ALTER TABLE #{old} RENAME CONSTRAINT #{pkey} TO #{old_pkey}"}]

    List.flatten([
      {"Fail fast instead of queueing behind a long query on the table.",
       "SET LOCAL lock_timeout = '5s'"},
      {nil, "ALTER TABLE #{table} RENAME TO #{quote_ident(c, t.old)}"},
      old_key,
      {nil,
       "CREATE TABLE #{table} (LIKE #{old} INCLUDING ALL EXCLUDING INDEXES) PARTITION BY RANGE (#{quote_ident(c, c.column)})"},
      {"This check is only about the old rows.",
       "ALTER TABLE #{table} DROP CONSTRAINT #{check_name(c)}"},
      {nil, "ALTER TABLE #{table} ADD CONSTRAINT #{pkey} PRIMARY KEY (#{key(c)})"},
      for(
        [name, definition] <- t.foreign_keys,
        do: {nil, "ALTER TABLE #{table} ADD CONSTRAINT #{name} #{definition}"}
      ),
      for(
        [sequence, column] <- t.sequences,
        do:
          {"Without this, dropping the old table would take the sequence with it.",
           "ALTER SEQUENCE #{sequence} OWNED BY #{table}.#{column}"}
      ),
      {nil,
       "ALTER TABLE #{table} ATTACH PARTITION #{old} FOR VALUES FROM (MINVALUE) TO (#{bound(c)})"},
      {nil, "ALTER TABLE #{old} DROP CONSTRAINT #{check_name(c)}"},
      for {[name | definition], i} <- Enum.with_index(t.indexes) do
        [
          {if(i == 0,
             do: "Postgres uses the old table's matching index instead of building a new one."
           ),
           "ALTER INDEX #{qualified(c, name)} RENAME TO #{quote_ident(c, old_index(name, c))}"},
          {nil, index_sql(table, definition)}
        ]
      end,
      {"Whoever could use the old table can use the new one.", grants_sql(table, old)}
    ])
  end

  defp index_sql(_table, [index, nil, nil]), do: index

  defp index_sql(table, [_index, name, definition]),
    do: "ALTER TABLE #{table} ADD CONSTRAINT #{name} #{definition}"

  # Reads the grants when it runs: roles differ between databases.
  defp grants_sql(table, old) do
    """
    DO $$
    DECLARE g record;
    BEGIN
      FOR g IN
        SELECT privilege_type AS privilege, is_grantable,
               CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END AS role
        FROM pg_class, aclexplode(relacl) WHERE oid = '#{old}'::regclass
      LOOP
        EXECUTE format('GRANT %s ON #{table} TO %s', g.privilege, g.role)
          || CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END;
      END LOOP;
    END $$
    """
  end

  defp new_key?(c), do: c.column not in c.table.key_columns

  defp key(c),
    do: Enum.map_join(Enum.uniq(c.table.key_columns ++ [c.column]), ", ", &quote_ident(c, &1))

  defp key_index(c), do: short(base(c.name) <> "_partition_key")
  defp check_name(c), do: quote_ident(c, short(base(c.name) <> "_before_split"))
  defp bound(c), do: "'#{c.split} 00:00:00+00'"

  # events_name_index becomes events_old_name_index.
  defp old_index(name, c) do
    base = base(c.name)

    if String.starts_with?(name, base <> "_"),
      do: short(c.table.old <> String.replace_prefix(name, base, "")),
      else: short(name <> "_old")
  end

  # Postgres truncates names to 63 bytes, which could make two the same.
  defp short(name) when byte_size(name) <= 63, do: name

  defp short(name) do
    hash = Base.encode16(<<:erlang.phash2(name)::32>>, case: :lower)
    (name |> binary_part(0, 54) |> String.replace_invalid("")) <> "_" <> hash
  end

  defp base(name), do: name |> String.split(".") |> List.last()
  defp schema(name), do: String.replace_suffix(name, base(name), "")

  defp qualified(c, name) do
    case schema(c.name) do
      "" -> quote_ident(c, name)
      schema -> quote_ident(c, String.trim_trailing(schema, ".")) <> "." <> quote_ident(c, name)
    end
  end

  defp quote_ident(c, name) do
    if name =~ ~r/^[a-z_][a-z0-9_]*$/ and name not in c.table.keywords,
      do: name,
      else: ~s("#{String.replace(name, ~s("), ~s(""))}")
  end

  @doc false
  def execute({comment, sql}) do
    call =
      if String.contains?(sql, ["\"", "\\", "\n"]) and not String.contains?(sql, ~s(""")),
        do: ~s(execute ~S"""\n#{String.trim_trailing(sql)}\n"""),
        else: "execute #{inspect(sql, printable_limit: :infinity)}"

    if comment, do: "\n# #{comment}\n#{call}\n", else: call <> "\n"
  end

  embed_template(:prepare, """
  defmodule <%= inspect(@mod) %> do
    use Ecto.Migration

    # CREATE INDEX CONCURRENTLY cannot run inside a transaction.
    @disable_ddl_transaction true
    @disable_migration_lock true

    def up do
  <%= for sql <- @up do %><%= execute(sql) %><% end %>
    end

    def down do
  <%= for sql <- @down do %><%= execute(sql) %><% end %>
    end
  end
  """)

  embed_template(:switch, """
  defmodule <%= inspect(@mod) %> do
    use Ecto.Migration

    # Must run before <%= @split %>: until then every row goes to the old table.
    def up do
  <%= for sql <- @sql do %><%= execute(sql) %><% end %>
      # The first partitions after the split.
      flush()

      EctoPartition.maintain(repo(), [<%= inspect(@table) %>], now: ~U[<%= @split %> 00:00:00Z])
    end
  end
  """)
end
