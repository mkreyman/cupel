defmodule Cupel.Test.Migrations.CupelV1 do
  use Ecto.Migration

  @spec up() :: :ok
  def up, do: Cupel.Migration.up(version: 1)

  @spec down() :: :ok
  def down, do: Cupel.Migration.down(version: 1)
end
