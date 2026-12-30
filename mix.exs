defmodule EctoPartition.MixProject do
  use Mix.Project

  @version "0.9.0"
  @source_url "https://github.com/eduardperreca/ecto_partition"

  def project do
    [
      app: :ecto_partition,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: [
        plt_add_apps: [:mix, :phoenix_live_dashboard],
        plt_local_path: "_build/plts",
        plt_core_path: "_build/plts"
      ],
      description:
        "Create and drop time-range partitions of Postgres tables from your Ecto app. Like pg_partman, without the extension.",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"}
      ],
      docs: [
        main: "EctoPartition",
        extras: [
          "README.md",
          "guides/getting_started.md",
          "guides/designing_a_table.md",
          "guides/retention.md",
          "guides/production.md",
          "guides/converting-a-table.md",
          "guides/ash.md",
          "CHANGELOG.md"
        ],
        groups_for_extras: [Guides: ~r"guides/"],
        source_url: @source_url,
        source_ref: "v#{@version}"
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:ecto_sql, "~> 3.10"},
      {:postgrex, ">= 0.17.0"},
      {:telemetry, "~> 1.0"},
      {:igniter, "~> 0.9", optional: true},
      {:phoenix_live_dashboard, "~> 0.8", optional: true},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end
end
