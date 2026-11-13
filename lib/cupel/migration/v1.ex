defmodule Cupel.Migration.V1 do
  @moduledoc false

  # Version 1: the cupel_spans table and its indexes. Every statement is idempotent, so a
  # deploy that re-runs it after the work was done but before it was recorded succeeds.

  use Ecto.Migration

  @doc "Creates cupel_spans and its indexes in `prefix`."
  @spec up(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def up(%{prefix: prefix}) do
    if prefix != "public" do
      execute("CREATE SCHEMA IF NOT EXISTS #{Cupel.Migration.quote_ident(prefix)}")
    end

    create_if_not_exists table(:cupel_spans, prefix: prefix) do
      add :trace_id, :text, null: false
      add :span_id, :text, null: false
      add :parent_span_id, :text
      add :scope, :text
      add :kind, :text, null: false
      add :name, :text, null: false
      add :model, :text
      add :provider, :text
      add :input, :jsonb
      add :output, :jsonb
      add :input_tokens, :integer
      add :output_tokens, :integer
      add :cost, :numeric, precision: 20, scale: 10
      add :status, :text, null: false
      add :error, :text
      add :started_at, :timestamptz, null: false
      add :duration_us, :bigint
      add :attributes, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :inserted_at, :timestamptz, null: false, default: fragment("now()")
    end

    # The unique index is also the trace_id lookup index (leading column).
    create_if_not_exists unique_index(:cupel_spans, [:trace_id, :span_id], prefix: prefix)
    create_if_not_exists index(:cupel_spans, [:scope, :started_at], prefix: prefix)
    create_if_not_exists index(:cupel_spans, [:started_at], prefix: prefix)

    # Store.usage/1 reads kind = $1 AND started_at >= $2. A composite index, not a partial
    # one on kind = 'llm': Ecto binds kind as a parameter, and once Postgres switches a
    # prepared statement to its generic plan it can no longer prove a partial index's
    # predicate from `kind = $1`.
    create_if_not_exists index(:cupel_spans, [:kind, :started_at], prefix: prefix)

    :ok
  end

  @doc "Drops cupel_spans, and with it its indexes, from `prefix`."
  @spec down(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def down(%{prefix: prefix}) do
    drop_if_exists table(:cupel_spans, prefix: prefix)
    :ok
  end
end
