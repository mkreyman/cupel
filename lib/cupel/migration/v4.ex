defmodule Cupel.Migration.V4 do
  @moduledoc false

  # Version 4 (#17 item 1): the prompt-cache token counts. A nullable column with no default
  # is a catalog change, so it rewrites no row and holds its lock only for a moment. Every
  # statement is idempotent.

  use Ecto.Migration

  @columns [:cache_read_tokens, :cache_write_tokens]

  @doc "Adds the prompt-cache token columns to `prefix`.cupel_spans."
  @spec up(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def up(%{prefix: prefix}) do
    alter table(:cupel_spans, prefix: prefix) do
      for column <- @columns, do: add_if_not_exists(column, :integer)
    end

    :ok
  end

  @doc "Drops the prompt-cache token columns from `prefix`.cupel_spans."
  @spec down(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def down(%{prefix: prefix}) do
    alter table(:cupel_spans, prefix: prefix) do
      for column <- @columns, do: remove_if_exists(column, :integer)
    end

    :ok
  end
end
