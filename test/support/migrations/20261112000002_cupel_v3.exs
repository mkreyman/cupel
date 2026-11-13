defmodule Cupel.Test.Migrations.CupelV3 do
  use Ecto.Migration

  # Version 3 builds its indexes CONCURRENTLY, which cannot run in a transaction.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @spec up() :: :ok
  def up, do: Cupel.Migration.up(version: 3)

  @spec down() :: :ok
  def down, do: Cupel.Migration.down(version: 3)
end
