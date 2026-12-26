defmodule EctoPartition.TestRepo do
  use Ecto.Repo, otp_app: :ecto_partition, adapter: Ecto.Adapters.Postgres
end

# A non-UTC session time zone, to check that bounds do not depend on it.
Application.put_env(:ecto_partition, EctoPartition.TestRepo,
  url: System.get_env("DATABASE_URL", "postgres://postgres:postgres@localhost:5441/postgres"),
  parameters: [timezone: "Europe/Rome"],
  log: false
)

{:ok, _} = EctoPartition.TestRepo.start_link()
ExUnit.start(capture_log: true)
