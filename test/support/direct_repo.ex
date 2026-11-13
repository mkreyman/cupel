defmodule Cupel.Test.DirectRepo do
  @moduledoc false
  # A repo on the test database with a plain pool, no sandbox: CREATE INDEX CONCURRENTLY
  # cannot run inside the sandbox's transaction. Only Cupel.MigrationV3Test starts it, per
  # test with start_supervised, and works in a schema of its own that it drops afterwards.
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end
