alias Ecto.Adapters.SQL.Sandbox

Application.ensure_all_started(:postgrex)

repo_config = Cupel.Test.Repo.config()

# Create the test database once, then migrate it with the files in test/support/migrations.
case Ecto.Adapters.Postgres.storage_up(repo_config) do
  :ok -> :ok
  {:error, :already_up} -> :ok
  {:error, reason} -> raise "could not create the test database: #{inspect(reason)}"
end

{:ok, _} = Cupel.Test.Repo.start_link()

Ecto.Migrator.run(Cupel.Test.Repo, Path.join(["test", "support", "migrations"]), :up,
  all: true,
  log: false
)

Sandbox.mode(Cupel.Test.Repo, :manual)

# The dashboard tests' port-less endpoint (US-1.10).
{:ok, _} = Cupel.Test.Endpoint.start_link()

ExUnit.start()
