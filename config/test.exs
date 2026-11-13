import Config

config :cupel, Cupel.Test.Repo,
  url: System.get_env("DATABASE_URL", "postgres://postgres:postgres@localhost/cupel_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2,
  priv: "test/support"

config :logger, level: :warning
