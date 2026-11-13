defmodule Cupel.Migration.V2 do
  @moduledoc false

  # Version 2: the eval tables cupel_datasets, cupel_examples, cupel_experiments and
  # cupel_results. Every statement is idempotent, so a deploy that re-runs it after the work
  # was done but before it was recorded succeeds. Cupel.Migration records the version
  # (the cupel_spans comment) after up and writes 1 back after down.

  use Ecto.Migration

  import Cupel.Migration, only: [quote_ident: 1]

  @doc "Creates the four eval tables and their indexes in `prefix`."
  @spec up(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def up(%{prefix: prefix}) do
    if prefix != "public" do
      execute("CREATE SCHEMA IF NOT EXISTS #{quote_ident(prefix)}")
    end

    datasets(prefix)
    examples(prefix)
    experiments(prefix)
    results(prefix)
    :ok
  end

  @doc "Drops the four eval tables, and with them their indexes, from `prefix`."
  @spec down(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def down(%{prefix: prefix}) do
    for table <- [:cupel_results, :cupel_experiments, :cupel_examples, :cupel_datasets] do
      drop_if_exists table(table, prefix: prefix)
    end

    :ok
  end

  defp datasets(prefix) do
    create_if_not_exists table(:cupel_datasets, prefix: prefix) do
      add :scope, :text
      add :name, :text, null: false
      add :description, :text
      timestamps(type: :timestamptz)
    end

    # A nil scope is one scope for uniqueness: Postgres treats NULLs as distinct, so the
    # index is on the coalesced value (Cupel.Dataset refuses "" as a scope for this reason).
    create_if_not_exists unique_index(:cupel_datasets, ["COALESCE(scope, '')", :name],
                           name: :cupel_datasets_scope_name_index,
                           prefix: prefix
                         )
  end

  defp examples(prefix) do
    create_if_not_exists table(:cupel_examples, prefix: prefix) do
      add :dataset_id,
          references(:cupel_datasets, on_delete: :delete_all, prefix: prefix),
          null: false

      add :input, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :expected, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :metadata, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :source_trace_id, :text
      add :source_span_id, :text
      timestamps(type: :timestamptz)
    end

    # A span id is unique only within its trace, so the copy key carries both. Hand-added
    # examples have NULL sources, which Postgres treats as distinct, so they never collide.
    create_if_not_exists unique_index(
                           :cupel_examples,
                           [:dataset_id, :source_trace_id, :source_span_id],
                           prefix: prefix
                         )

    create_if_not_exists index(:cupel_examples, [:dataset_id, :id], prefix: prefix)
  end

  defp experiments(prefix) do
    create_if_not_exists table(:cupel_experiments, prefix: prefix) do
      add :dataset_id,
          references(:cupel_datasets, on_delete: :delete_all, prefix: prefix),
          null: false

      add :scope, :text
      add :name, :text, null: false
      add :task_version, :text
      add :metadata, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :started_at, :timestamptz, null: false
      add :finished_at, :timestamptz
      timestamps(type: :timestamptz)
    end

    create_if_not_exists unique_index(:cupel_experiments, [:dataset_id, :name], prefix: prefix)

    create_if_not_exists index(:cupel_experiments, [:scope, "started_at DESC"],
                           name: :cupel_experiments_scope_started_at_index,
                           prefix: prefix
                         )
  end

  defp results(prefix) do
    create_if_not_exists table(:cupel_results, prefix: prefix) do
      add :experiment_id,
          references(:cupel_experiments, on_delete: :delete_all, prefix: prefix),
          null: false

      add :example_id,
          references(:cupel_examples, on_delete: :delete_all, prefix: prefix),
          null: false

      add :output, :jsonb
      add :scores, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :status, :text, null: false
      add :error, :text
      add :duration_us, :bigint
      timestamps(type: :timestamptz, updated_at: false)
    end

    create_if_not_exists unique_index(:cupel_results, [:experiment_id, :example_id],
                           prefix: prefix
                         )

    # Deleting an example (or its dataset) cascades to its results by example_id, which
    # the unique index above cannot serve (it leads with experiment_id).
    create_if_not_exists index(:cupel_results, [:example_id], prefix: prefix)

    # Postgres has no ADD CONSTRAINT IF NOT EXISTS, so the check is added only when the
    # table does not carry it yet.
    execute("""
    DO $cupel_v2$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_class t ON t.oid = c.conrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
        WHERE c.conname = 'cupel_results_status_check'
          AND t.relname = 'cupel_results'
          AND n.nspname = #{quote_literal(prefix)}
      ) THEN
        ALTER TABLE #{quote_ident(prefix)}.cupel_results
          ADD CONSTRAINT cupel_results_status_check
          CHECK (status IN ('ok', 'error', 'timeout'));
      END IF;
    END
    $cupel_v2$
    """)
  end

  defp quote_literal(value), do: "'" <> String.replace(value, "'", "''") <> "'"
end
