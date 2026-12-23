defmodule Cupel.Test.Migrations.CupelV4 do
  use Ecto.Migration

  @spec up() :: :ok
  def up, do: Cupel.Migration.up(version: 4)

  @spec down() :: :ok
  def down, do: Cupel.Migration.down(version: 4)
end
