defmodule Cupel.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/mkreyman/cupel"

  def project do
    [
      app: :cupel,
      version: @version,
      elixir: "~> 1.17",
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

  # Each runtime floor, the optional OpenTelemetry ones included, is the lowest version CI's
  # lowest-deps job passes with (dep_floor/2).
  # ecto_sql 3.12 is the first whose Ecto (3.12) leaves the query prefix off a CTE name;
  # the pruner's delete joins its CTE under a prefix.
  defp deps do
    [
      {:ecto_sql, dep_floor("~> 3.12", "3.12.0")},
      {:postgrex, dep_floor("~> 0.19", "0.19.0")},
      # The bundled client (priv/static/cupel.js) is LiveView 1.2.18, so the server stays on
      # the 1.2 minor (hardening #11 item 25). 1.2.17 is the first release where a crafted
      # join cannot skip a live_session's on_mount hooks (CVE-2026-126334, CVE-2026-147458),
      # and Cupel.Web.Auth is such a hook.
      {:phoenix_live_view, dep_floor("~> 1.2.17", "1.2.17")},
      # Cupel.MCP.Plug is a Plug; phoenix already brings plug, so this fetches nothing new.
      {:plug, dep_floor("~> 1.15", "1.15.0")},
      {:jason, dep_floor("~> 1.4", "1.4.0")},
      {:decimal, dep_floor("~> 2.0 or ~> 3.0", "2.0.0")},
      {:telemetry, dep_floor("~> 1.0", "1.0.0")},
      # Optional: Cupel.OpenTelemetry.Exporter compiles only when the host has them (US-1.7).
      # runtime: false keeps Cupel from starting the SDK, which is the host's to configure
      # and start (and global state in Cupel's own tests).
      {:opentelemetry_api, dep_floor("~> 1.5", "1.5.0"), optional: true, runtime: false},
      {:opentelemetry, dep_floor("~> 1.7", "1.7.0"), optional: true, runtime: false},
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

  # A runtime dependency's requirement, or, with CUPEL_LOWEST_DEPS=1 (CI's lowest-deps
  # job), exactly its floor, so the floor each requirement states is a tested one.
  defp dep_floor(requirement, lowest) do
    if System.get_env("CUPEL_LOWEST_DEPS") == "1", do: "== " <> lowest, else: requirement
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
      files:
        ~w(lib priv/static priv/cupel .formatter.exs mix.exs README.md LICENSE CHANGELOG.md SECURITY.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "SECURITY.md"],
      source_ref: "v#{@version}",
      # The changelog names internal modules by design; they are not linked.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"]
    ]
  end
end
