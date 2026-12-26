defmodule Mix.Tasks.EctoPartition.Status do
  @shortdoc "Prints the partitions of range-partitioned tables"

  @moduledoc """
  Prints each partition with its bounds and size.

      mix ecto_partition.status            # every range-partitioned table
      mix ecto_partition.status events     # only these tables
      mix ecto_partition.status -r MyApp.Repo events

  The repo defaults to the `:ecto_repos` of your app, like the Ecto tasks.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")

    {_opts, tables} =
      OptionParser.parse!(args, strict: [repo: [:string, :keep]], aliases: [r: :repo])

    for repo <- Mix.Ecto.parse_repo(args) do
      Mix.Ecto.ensure_repo(repo, args)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &print(&1, tables))
    end

    :ok
  end

  defp print(repo, []) do
    %{rows: rows} =
      repo.query!(
        "SELECT partrelid::regclass::text FROM pg_partitioned_table WHERE partstrat = 'r' ORDER BY 1"
      )

    if rows == [], do: Mix.shell().info("No range-partitioned tables in #{inspect(repo)}")
    print(repo, List.flatten(rows))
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
          [p.name, bound(p, :from), bound(p, :to), size]
        end

      Mix.shell().info("#{table} (#{length(partitions)} partitions, bounds in UTC)")
      Enum.each(align(rows), &Mix.shell().info("  " <> &1))
    end
  end

  defp bound(%{default: true}, :from), do: "DEFAULT"
  defp bound(%{default: true}, :to), do: ""

  defp bound(p, key) do
    case Map.fetch!(p, key) do
      nil -> "unbounded"
      int when is_integer(int) -> Integer.to_string(int)
      datetime -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M")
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
