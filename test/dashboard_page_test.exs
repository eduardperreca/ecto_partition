defmodule EctoPartition.DashboardPageTest do
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias EctoPartition.TestRepo, as: Repo

  defmodule Router do
    use Phoenix.Router
    import Phoenix.LiveDashboard.Router

    pipeline :browser do
      plug(:fetch_session)
    end

    scope "/" do
      pipe_through(:browser)
      live_dashboard("/dashboard", additional_pages: [partitions: EctoPartition.DashboardPage])
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :ecto_partition

    @session [store: :cookie, key: "_test", signing_salt: "ecto_partition"]
    socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])
    plug(Plug.Session, @session)
    plug(Router)
  end

  @endpoint Endpoint
  @cleanup "DROP TABLE IF EXISTS events, numbers CASCADE"

  setup do
    Repo.query!(@cleanup)
    on_exit(fn -> Repo.query!(@cleanup) end)
    Repo.query!("CREATE TABLE events (at timestamptz NOT NULL) PARTITION BY RANGE (at)")
    :ok
  end

  # The status of a process that has not run yet, held by the test process.
  defp overview(table, now, run \\ nil) do
    status = %{repo: Repo, tables: [table], runs: %{table => run}}
    Process.put({EctoPartition, :status}, status)
    [overview] = EctoPartition.overview(now)
    overview
  end

  test "the next partition to be created and removed" do
    now = ~U[2026-12-26 10:00:00Z]
    table = [table: "events", interval: :month, premake: 1, retention: {6, :month}]
    assert %{next_created: {"events_p2026_12", :now}, next_removed: nil} = overview(table, now)

    EctoPartition.maintain(Repo, [table], now: now)

    assert %{
             next_created: {"events_p2027_02", ~D[2027-01-01]},
             next_removed: {"events_p2026_12", ~D[2027-07-01]}
           } = overview(table, now)

    assert %{next_removed: {"events_p2026_12", :now}} = overview(table, ~U[2027-07-01 00:00:00Z])

    # A period the last run skipped is not the next one.
    run = %{at: now, error: nil, skipped: ["events_p2027_02"]}
    assert %{next_created: {"events_p2027_03", ~D[2027-02-01]}} = overview(table, now, run)

    Repo.query!(
      "CREATE TABLE events_rest PARTITION OF events FOR VALUES FROM ('2027-02-01 00:00+00') TO (MAXVALUE)"
    )

    assert %{next_created: nil} = overview(table, now)
  end

  test "the removal date matches the day maintenance removes the partition" do
    Repo.query!(
      "CREATE TABLE events_old PARTITION OF events FOR VALUES FROM ('2026-08-24 00:00+00') TO ('2026-08-31 00:00+00')"
    )

    table = [table: "events", interval: :week, premake: 0, retention: {6, :month}]

    assert %{next_removed: {"events_old", ~D[2027-03-01]}} =
             overview(table, ~U[2026-12-26 10:00:00Z])

    for {now, dropped} <- [
          {~U[2027-02-28 23:59:59Z], []},
          {~U[2027-03-01 00:00:00Z], ["events_old"]}
        ],
        do: assert([%{dropped: ^dropped}] = EctoPartition.maintain(Repo, [table], now: now))
  end

  test "integer ranges" do
    Repo.query!("CREATE TABLE numbers (id bigint NOT NULL) PARTITION BY RANGE (id)")
    table = [table: "numbers", interval: {:integer, 1000}, premake: 2]
    now = DateTime.utc_now()
    EctoPartition.maintain(Repo, [table])
    assert %{next_created: {"numbers_p3000", 1000}, next_removed: nil} = overview(table, now)

    Repo.query!("INSERT INTO numbers VALUES (1000)")
    assert %{next_created: {"numbers_p3000", :now}} = overview(table, now)
  end

  test "the page shows the tables of the running processes" do
    Application.put_env(:ecto_partition, Endpoint,
      secret_key_base: String.duplicate("a", 64),
      live_view: [signing_salt: "ecto_partition"],
      pubsub_server: EctoPartition.TestPubSub,
      server: false
    )

    # LiveDashboard's own search and limit forms have no id.
    Application.put_env(:phoenix_live_view, :test_warnings, missing_form_id: :ignore)

    start_supervised!({Phoenix.PubSub, name: EctoPartition.TestPubSub})
    start_supervised!(Endpoint)

    {:ok, _view, html} = live(build_conn(), "/dashboard/partitions")
    assert html =~ "No EctoPartition process is running"

    Repo.query!("CREATE TABLE events_default PARTITION OF events DEFAULT")
    Repo.query!("INSERT INTO events VALUES (now())")
    Repo.query!("ANALYZE events_default")

    tables = [[table: "events", interval: :month, premake: 1], [table: "gone", interval: :day]]
    pid = start_supervised!({EctoPartition, repo: Repo, tables: tables})
    :sys.get_state(pid)

    {:ok, view, html} = live(build_conn(), "/dashboard/partitions")
    today = Date.utc_today()
    current = Calendar.strftime(today, "events_p%Y_%m")
    created = today |> Date.shift(month: 1) |> Calendar.strftime("events_p%Y_%m")

    assert html =~ "events (EctoPartition.TestRepo)"
    assert html =~ current
    assert html =~ created
    assert html =~ "DEFAULT"
    assert html =~ "unknown"
    # The table that does not exist, in the last run and now.
    assert html =~ "failed: "
    assert html =~ "gone"

    html = render_patch(view, "/dashboard/partitions?search=default&sort_by=rows")
    assert html =~ "events_default"
    refute view |> element("#partitions-table tbody") |> render() =~ created

    # The dashboard's timer loads the tables again.
    Repo.query!("DROP TABLE events_default")
    send(view.pid, :refresh)
    refute render(view) =~ "events_default"
  end
end
