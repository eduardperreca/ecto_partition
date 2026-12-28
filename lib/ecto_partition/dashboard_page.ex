if Code.ensure_loaded?(Phoenix.LiveDashboard.PageBuilder) do
  defmodule EctoPartition.DashboardPage do
    @moduledoc """
    A [Phoenix LiveDashboard](https://hex.pm/packages/phoenix_live_dashboard)
    page that shows the maintained tables and their partitions.

        # lib/my_app_web/router.ex
        live_dashboard "/dashboard", additional_pages: [partitions: EctoPartition.DashboardPage]

    For each table it shows the last run, the next partition to be created, the
    next one retention will remove and what the last run skipped, then every
    partition with its bounds and Postgres's estimate of its rows.

    The tables are those of the `EctoPartition` processes on the node selected
    in the dashboard. Tables maintained only by calling
    `EctoPartition.maintain/3`, for example from Oban, are not listed. The last
    run is kept in memory, by the process that did it.
    """

    use Phoenix.LiveDashboard.PageBuilder

    @title "Partitions"

    @impl true
    def init(opts), do: {:ok, opts, module: EctoPartition}

    @impl true
    def menu_link(_session, capabilities) do
      if EctoPartition in capabilities.modules,
        do: {:ok, @title},
        else: {:disabled, @title}
    end

    @impl true
    def mount(_params, _session, socket), do: {:ok, load(socket)}

    @impl true
    def handle_refresh(socket), do: {:noreply, load(socket)}

    @impl true
    def render(assigns) do
      ~H"""
      <p :if={@tables == []}>No EctoPartition process is running on this node.</p>
      <.fields_card
        :for={t <- @tables}
        title={"#{t.table} (#{inspect(t.repo)})"}
        fields={fields(t)}
      />
      <.live_table
        id="partitions-table"
        dom_id="partitions-table"
        page={@page}
        title="Partitions"
        hint="Bounds are in UTC. Rows are Postgres's estimate, unknown until a partition is analyzed."
        row_fetcher={fn params, _node -> fetch(@tables, params) end}
        rows_name="partitions"
      >
        <:col field={:name} header="Partition" sortable={:asc} />
        <:col field={:table} />
        <:col field={:from} />
        <:col field={:to} />
        <:col :let={p} field={:rows} header="Rows (estimate)" text_align="right" sortable={:desc}>
          <%= if p.rows < 0, do: "unknown", else: p.rows %>
        </:col>
      </.live_table>
      """
    end

    defp load(socket) do
      tables = :erpc.call(socket.assigns.page.node, EctoPartition, :overview, [])
      assign(socket, :tables, Enum.sort_by(tables, &{&1.table, &1.repo}))
    end

    defp fields(%{error: nil} = t) do
      [
        {"Last run", last_run(t.last_run)},
        {"Next created", next(t.next_created)},
        {"Next removed", next(t.next_removed)},
        {"Skipped in the last run (rows in the DEFAULT partition, or kept by before_drop)",
         skipped(t.last_run)}
      ]
    end

    defp fields(t), do: [{"Last run", last_run(t.last_run)}, {"Error", t.error}]

    defp last_run(nil), do: "not finished yet"

    defp last_run(run) do
      at = Calendar.strftime(run.at, "%Y-%m-%d %H:%M:%S UTC")
      if run.error, do: "#{at}, failed: #{run.error}", else: at
    end

    defp next(nil), do: "none"
    defp next({name, :now}), do: "#{name}, at the next run"
    defp next({name, key}) when is_integer(key), do: "#{name}, when the key reaches #{key}"
    defp next({name, date}), do: "#{name}, from #{date}"

    defp skipped(%{skipped: [_ | _] = names}), do: Enum.join(names, ", ")
    defp skipped(_run), do: "none"

    defp fetch(tables, %{search: search, sort_by: sort_by, sort_dir: sort_dir, limit: limit}) do
      rows =
        for t <- tables,
            p <- t.partitions,
            search == nil or String.contains?("#{t.table} #{p.name}", search) do
          %{
            name: p.name,
            table: t.table,
            from: EctoPartition.format_bound(p, :from),
            to: EctoPartition.format_bound(p, :to),
            rows: p.rows
          }
        end

      {rows |> sort(sort_by, sort_dir) |> Enum.take(limit), length(rows)}
    end

    # Rows come by table and lower bound. That is the order for :name, since
    # the names of integer ranges don't sort like their numbers.
    defp sort(rows, :name, :asc), do: rows
    defp sort(rows, :name, :desc), do: Enum.reverse(rows)
    defp sort(rows, :rows, dir), do: Enum.sort_by(rows, & &1.rows, dir)
  end
end
