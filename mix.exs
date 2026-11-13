defmodule Cupel.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/mkreyman/cupel"

  def project do
    [
      app: :cupel,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: "LLM tracing and evals for Elixir and Phoenix, stored in your own Postgres.",
      package: package(),
      docs: docs(),
      source_url: @source_url,
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        # The OpenTelemetry deps are runtime: false, so they are added by name.
        plt_add_apps: [:mix, :ex_unit, :opentelemetry, :opentelemetry_api]
      ]
    ]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.14"},
      {:postgrex, "~> 0.22"},
      {:phoenix_live_view, "~> 1.2.0"},
      # Cupel.MCP.Plug is a Plug; phoenix already brings plug, so this fetches nothing new.
      {:plug, "~> 1.20"},
      {:jason, "~> 1.4"},
      {:decimal, "~> 3.2"},
      {:telemetry, "~> 1.4"},
      # Optional: Cupel.OpenTelemetry.Exporter compiles only when the host has them (US-1.7).
      # runtime: false keeps Cupel from starting the SDK, which is the host's to configure
      # and start (and global state in Cupel's own tests).
      {:opentelemetry_api, "~> 1.5", optional: true, runtime: false},
      {:opentelemetry, "~> 1.7", optional: true, runtime: false},
      # Dev and test only (DESIGN.md § Dependencies): the asset build, the `mix dev` demo
      # endpoint, and the HTML parser Phoenix.LiveViewTest uses. None ship to the host.
      {:esbuild, "~> 0.10.1", only: :dev, runtime: false},
      {:bandit, "~> 1.14", only: :dev},
      {:lazy_html, "~> 0.1.14", only: :test},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  # The commit hook's gate; CI runs the same steps one by one.
  defp aliases do
    [
      dev: "run --no-halt dev.exs",
      "assets.build": ["esbuild cupel_js", "esbuild cupel_css"],
      precommit: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "dialyzer",
        "test"
      ]
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv/static priv/cupel .formatter.exs mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "v#{@version}",
      # The changelog names internal modules by design; they are not linked.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"]
    ]
  end
end
