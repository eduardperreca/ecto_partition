defmodule Mix.Tasks.EctoPartition.Status do
  @shortdoc "Prints the partitions of range-partitioned tables"

  @moduledoc """
  Prints each partition with its bounds and size.

      mix ecto_partition.status            # every range-partitioned table
      mix ecto_partition.status events     # only these tables
      mix ecto_partition.status -r MyApp.Repo events
      mix ecto_partition.status events --check --premake 2

  With `--check` it also prints what needs attention and exits with status 1 if
  there is anything, for a deploy step or a cron alert. `--premake` is how many
  partitions must be ready after the current one, 1 by default. See
  `EctoPartition.check/3`, which you can call where Mix is missing, as in a release.

  The repo defaults to the `:ecto_repos` of your app, like the Ecto tasks.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")

    {opts, tables} =
      OptionParser.parse!(args,
        strict: [repo: [:string, :keep], check: :boolean, premake: :integer],
        aliases: [r: :repo]
      )

    if opts[:premake] && !opts[:check], do: Mix.raise("--premake needs --check")

    problems =
      for repo <- Mix.Ecto.parse_repo(args) do
        Mix.Ecto.ensure_repo(repo, args)
        {:ok, problems, _} = Ecto.Migrator.with_repo(repo, &status(&1, tables, opts))
        problems
      end

    if Enum.sum(problems) > 0, do: Mix.raise("Some partitioned tables need attention")
    :ok
  end

  # Returns the number of problems.
  defp status(repo, tables, opts) do
    tables = if tables == [], do: all_tables(repo), else: tables
    print(repo, tables)
    if opts[:check], do: check(repo, tables, Keyword.take(opts, [:premake])), else: 0
  end

  defp check(repo, tables, opts) do
    problems = for t <- tables, p <- EctoPartition.check(repo, t, opts), do: "#{t}: #{p}"
    Enum.each(problems, &Mix.shell().error(&1))
    length(problems)
  end

  # Unquoted, as EctoPartition takes them.
  defp all_tables(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT CASE WHEN pg_table_is_visible(c.oid) THEN relname ELSE nspname || '.' || relname END
      FROM pg_partitioned_table
      JOIN pg_class c ON c.oid = partrelid
      JOIN pg_namespace n ON n.oid = relnamespace
      WHERE partstrat = 'r' ORDER BY 1
      """)

    if rows == [], do: Mix.shell().info("No range-partitioned tables in #{inspect(repo)}")
    List.flatten(rows)
  end

  defp print(repo, tables) do
    for table <- tables do
      partitions = EctoPartition.list(repo, table)

      %{rows: sizes} =
        repo.query!(
          "SELECT pg_size_pretty(pg_total_relation_size(n::regclass)) FROM unnest($1::text[]) WITH ORDINALITY AS u(n, i) ORDER BY i",
          [Enum.map(partitions, & &1.name)]
        )

      rows =
        for {p, [size]} <- Enum.zip(partitions, sizes) do
          [p.name, EctoPartition.format_bound(p, :from), EctoPartition.format_bound(p, :to), size]
        end

      Mix.shell().info("#{table} (#{length(partitions)} partitions, bounds in UTC)")
      Enum.each(align(rows), &Mix.shell().info("  " <> &1))
    end
  end

  defp align([]), do: []

  defp align(rows) do
    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn col -> col |> Enum.map(&String.length/1) |> Enum.max() end)

    for row <- rows do
      row
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, w} -> String.pad_trailing(cell, w) end)
      |> String.trim_trailing()
    end
  end
end
