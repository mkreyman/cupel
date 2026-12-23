defmodule Cupel.Migration.V4 do
  @moduledoc false

  # Version 4 (#17 item 1): the prompt-cache token counts. A nullable column with no default
  # is a catalog change, so it rewrites no row and holds its lock only for a moment. Every
  # statement is idempotent.

  use Ecto.Migration

  import Cupel.Migration, only: [quote_ident: 1]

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
    # IF EXISTS on the table too: down after the tables are gone succeeds, as V3's does.
    for column <- @columns do
      execute(
        "ALTER TABLE IF EXISTS #{quote_ident(prefix)}.cupel_spans " <>
          "DROP COLUMN IF EXISTS #{column}"
      )
    end

    :ok
  end
end
