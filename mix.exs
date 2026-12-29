defmodule GsmlgApp.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "1.2.0",
      start_permanent: Mix.env() == :prod,
      listeners: [Phoenix.CodeReloader],
      deps: deps(),
      # Include the lookup decoder even when the restored umbrella metadata predates it.
      dialyzer: [plt_add_apps: [:mmdb2_decoder]],
      aliases: aliases(),
      releases: [
        gsmlg_app_backend: [
          include_executables_for: [:unix],
          applications: [
            gsmlg_app_admin: :permanent,
            gsmlg_app_admin_web: :permanent,
            gsmlg_app: :permanent,
            gsmlg_app_web: :permanent
          ]
        ],
        gsmlg_app_admin: [
          include_executables_for: [:unix],
          applications: [
            gsmlg_app_admin: :permanent,
            gsmlg_app_admin_web: :permanent
          ]
        ],
        gsmlg_app: [
          include_executables_for: [:unix],
          applications: [
            gsmlg_app: :permanent,
            gsmlg_app_web: :permanent
          ]
        ]
      ]
    ]
  end

  defp deps do
    [
      # Required to run "mix format" on ~H/.heex files from the umbrella root
      {:phoenix_live_view, ">= 1.0.0"},
      {:websock_adapter, "~> 0.12", hex: :gaoxy_websock_adapter, override: true},
      {:idna, "~> 7.0"},
      # Alpine releases require the corrected QuickBEAM musl NIFs.
      {:duskmoon_bundler, "~> 10.0"},
      # Code quality tools
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: [
        "deps.get",
        "assets.setup",
        "ecto.setup",
        "assets.build"
      ],
      "ecto.setup": ["do --app gsmlg_app_admin cmd mix ecto.setup"],
      "ecto.reset": ["do --app gsmlg_app_admin cmd mix ecto.reset"],
      "assets.setup": ["npm.install"],
      "assets.build": [
        "do --app gsmlg_app_web cmd mix assets.build",
        "do --app gsmlg_app_admin_web cmd mix assets.build"
      ],
      "assets.deploy": [
        "do --app gsmlg_app_web cmd mix assets.deploy",
        "do --app gsmlg_app_admin_web cmd mix assets.deploy"
      ],
      lint: ["cmd mix lint"]
    ]
  end
end
