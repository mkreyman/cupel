import Config

# Cupel reads no application environment at run time. This file configures only the
# test harness (Cupel.Test.Repo) and dev/test tooling.

if config_env() == :dev do
  # The dashboard's assets, built into priv/static by `mix assets.build` (US-1.10) and
  # committed, so a host needs no bundler. esbuild is a dev-only dependency.
  config :esbuild,
    version: "0.25.0",
    cupel_js: [
      args: ~w(js/cupel.js --bundle --minify --target=es2020 --outfile=../priv/static/cupel.js),
      cd: Path.expand("../assets", __DIR__),
      env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
    ],
    cupel_css: [
      args: ~w(css/cupel.css --bundle --minify --outfile=../priv/static/cupel.css),
      cd: Path.expand("../assets", __DIR__)
    ]
end

if config_env() == :test do
  import_config "test.exs"
end
