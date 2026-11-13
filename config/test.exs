import Config

config :cupel, Cupel.Test.Repo,
  url: System.get_env("DATABASE_URL", "postgres://postgres:postgres@localhost/cupel_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2,
  priv: "test/support"

# The port-less endpoint the dashboard's LiveView tests dispatch through (US-1.10).
config :cupel, Cupel.Test.Endpoint,
  secret_key_base: String.duplicate("cupel-test-secret-key-base-", 4),
  live_view: [signing_salt: "cupel-test-salt"],
  render_errors: [formats: [html: Cupel.Test.ErrorHTML], layout: false],
  server: false

# Phoenix.Logger stays uninstalled, so a line captured by capture_log in a dashboard test
# is one Cupel or the resolver logged, never Phoenix's own request or mount line.
config :phoenix, :logger, false

config :logger, level: :warning
