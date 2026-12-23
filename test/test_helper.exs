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

# The restricted login query_sql can read through (#10).
:ok = Cupel.Test.ReaderRepo.setup!(Cupel.Test.Repo)

{:ok, _} =
  repo_config
  |> Keyword.drop([:name, :telemetry_prefix])
  |> Keyword.merge(
    username: Cupel.Test.ReaderRepo.role(),
    password: Cupel.Test.ReaderRepo.role(),
    pool: DBConnection.ConnectionPool,
    pool_size: 2
  )
  |> Cupel.Test.ReaderRepo.start_link()

Sandbox.mode(Cupel.Test.Repo, :manual)

# The dashboard tests' port-less endpoint (US-1.10).
{:ok, _} = Cupel.Test.Endpoint.start_link()

ExUnit.start()
