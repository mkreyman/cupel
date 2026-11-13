defmodule Cupel.Test.Migrations.CupelV2 do
  use Ecto.Migration

  @spec up() :: :ok
  def up, do: Cupel.Migration.up(version: 2)

  @spec down() :: :ok
  def down, do: Cupel.Migration.down(version: 2)
end
