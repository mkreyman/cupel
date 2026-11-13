defmodule Cupel.MigrationV2Test do
  use Cupel.DataCase, async: true

  alias Cupel.Migration

  defmodule UpV1 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 1, prefix: prefix())
  end

  defmodule UpV2 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 2, prefix: prefix())
  end

  defmodule DownV2 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.down(version: 2, prefix: prefix())
  end

  defmodule DownV1 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.down(version: 1, prefix: prefix())
  end

  # Calls Cupel.Migration.V2 directly, skipping the installed-version check, so a repeat
  # really re-runs every statement of version 2.
  defmodule RawV2 do
    @moduledoc false
    use Ecto.Migration
    alias Cupel.Migration.V2
    @spec up() :: :ok
    def up, do: V2.up(%{prefix: prefix()})
  end

  @eval_tables ["cupel_datasets", "cupel_examples", "cupel_experiments", "cupel_results"]

  setup do
    prefix = "sl_mig2_#{System.unique_integer([:positive])}"
    Repo.query!(~s(CREATE SCHEMA IF NOT EXISTS "#{prefix}"))
    %{prefix: prefix}
  end

  # As Cupel.MigrationTest: a fresh version per call, so the migrator never answers
  # :already_up and every repeat really runs; no migration lock inside the sandbox.
  defp migrate(mod, prefix) do
    :ok =
      Ecto.Migrator.up(
        Repo,
        99_000_000_000_000 + System.unique_integer([:positive, :monotonic]),
        mod,
        prefix: prefix,
        log: false,
        migration_lock: false
      )
  end

  defp tables(prefix) do
    Repo.query!(
      """
      SELECT table_name FROM information_schema.tables
      WHERE table_schema = $1 AND left(table_name, 6) = 'cupel_'
      ORDER BY table_name
      """,
      [prefix]
    ).rows
    |> List.flatten()
  end

  defp columns(prefix, table) do
    Repo.query!(
      """
      SELECT column_name, data_type, is_nullable, column_default
      FROM information_schema.columns
      WHERE table_schema = $1 AND table_name = $2
      ORDER BY ordinal_position
      """,
      [prefix, table]
    ).rows
    |> Enum.map(fn [name, type, nullable, default] -> {name, type, nullable, default} end)
  end

  defp indexes(prefix) do
    Repo.query!(
      "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = $1 ORDER BY indexname",
      [prefix]
    ).rows
    |> Map.new(fn [name, definition] -> {name, definition} end)
  end

  # {table, column, referenced table, delete rule}
  defp foreign_keys(prefix) do
    Repo.query!(
      """
      SELECT tc.table_name, kcu.column_name, ccu.table_name, rc.delete_rule
      FROM information_schema.table_constraints tc
      JOIN information_schema.key_column_usage kcu
        ON kcu.constraint_name = tc.constraint_name AND kcu.constraint_schema = tc.constraint_schema
      JOIN information_schema.constraint_column_usage ccu
        ON ccu.constraint_name = tc.constraint_name AND ccu.constraint_schema = tc.constraint_schema
      JOIN information_schema.referential_constraints rc
        ON rc.constraint_name = tc.constraint_name AND rc.constraint_schema = tc.constraint_schema
      WHERE tc.constraint_type = 'FOREIGN KEY' AND tc.table_schema = $1
      ORDER BY 1, 2
      """,
      [prefix]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp checks(prefix) do
    Repo.query!(
      """
      SELECT c.conname, pg_get_constraintdef(c.oid)
      FROM pg_constraint c JOIN pg_namespace n ON n.oid = c.connamespace
      WHERE n.nspname = $1 AND c.contype = 'c'
      """,
      [prefix]
    ).rows
  end

  defp snapshot(prefix) do
    {tables(prefix), Enum.map(@eval_tables, &columns(prefix, &1)), indexes(prefix),
     foreign_keys(prefix), checks(prefix)}
  end

  defp assert_eval_schema(prefix) do
    assert tables(prefix) ==
             ["cupel_datasets", "cupel_examples", "cupel_experiments"] ++
               ["cupel_results", "cupel_spans"]

    assert columns(prefix, "cupel_datasets") |> Enum.map(&Tuple.delete_at(&1, 3)) == [
             {"id", "bigint", "NO"},
             {"scope", "text", "YES"},
             {"name", "text", "NO"},
             {"description", "text", "YES"},
             {"inserted_at", "timestamp with time zone", "NO"},
             {"updated_at", "timestamp with time zone", "NO"}
           ]

    assert columns(prefix, "cupel_examples") == [
             {"id", "bigint", "NO", "nextval('#{prefix}.cupel_examples_id_seq'::regclass)"},
             {"dataset_id", "bigint", "NO", nil},
             {"input", "jsonb", "NO", "'{}'::jsonb"},
             {"expected", "jsonb", "NO", "'{}'::jsonb"},
             {"metadata", "jsonb", "NO", "'{}'::jsonb"},
             {"source_trace_id", "text", "YES", nil},
             {"source_span_id", "text", "YES", nil},
             {"inserted_at", "timestamp with time zone", "NO", nil},
             {"updated_at", "timestamp with time zone", "NO", nil}
           ]

    assert columns(prefix, "cupel_experiments") |> Enum.map(&Tuple.delete_at(&1, 3)) == [
             {"id", "bigint", "NO"},
             {"dataset_id", "bigint", "NO"},
             {"scope", "text", "YES"},
             {"name", "text", "NO"},
             {"task_version", "text", "YES"},
             {"metadata", "jsonb", "NO"},
             {"started_at", "timestamp with time zone", "NO"},
             {"finished_at", "timestamp with time zone", "YES"},
             {"inserted_at", "timestamp with time zone", "NO"},
             {"updated_at", "timestamp with time zone", "NO"}
           ]

    assert columns(prefix, "cupel_results") |> Enum.map(&Tuple.delete_at(&1, 3)) == [
             {"id", "bigint", "NO"},
             {"experiment_id", "bigint", "NO"},
             {"example_id", "bigint", "NO"},
             {"output", "jsonb", "YES"},
             {"scores", "jsonb", "NO"},
             {"status", "text", "NO"},
             {"error", "text", "YES"},
             {"duration_us", "bigint", "YES"},
             {"inserted_at", "timestamp with time zone", "NO"}
           ]

    defs = indexes(prefix)

    assert defs["cupel_datasets_scope_name_index"] =~
             ~r/UNIQUE INDEX .*\(COALESCE\(scope, ''::text\), name\)/

    assert defs["cupel_examples_dataset_id_source_trace_id_source_span_id_index"] =~
             ~r/UNIQUE INDEX .*\(dataset_id, source_trace_id, source_span_id\)/

    assert defs["cupel_examples_dataset_id_id_index"] =~ "(dataset_id, id)"

    assert defs["cupel_experiments_dataset_id_name_index"] =~
             ~r/UNIQUE INDEX .*\(dataset_id, name\)/

    assert defs["cupel_experiments_scope_started_at_index"] =~ "(scope, started_at DESC)"

    assert defs["cupel_results_experiment_id_example_id_index"] =~
             ~r/UNIQUE INDEX .*\(experiment_id, example_id\)/

    # G21: the ON DELETE CASCADE from cupel_examples looks results up by example_id.
    assert defs["cupel_results_example_id_index"] =~ ~r/INDEX .*\(example_id\)/
    refute defs["cupel_results_example_id_index"] =~ "UNIQUE"

    assert foreign_keys(prefix) == [
             {"cupel_examples", "dataset_id", "cupel_datasets", "CASCADE"},
             {"cupel_experiments", "dataset_id", "cupel_datasets", "CASCADE"},
             {"cupel_results", "example_id", "cupel_examples", "CASCADE"},
             {"cupel_results", "experiment_id", "cupel_experiments", "CASCADE"}
           ]

    assert [["cupel_results_status_check", check]] = checks(prefix)
    assert check =~ "'ok'"
    assert check =~ "'error'"
    assert check =~ "'timeout'"
  end

  # TC-1.13.1
  test "up(version: 2) twice, down(version: 2) twice, then up again", %{prefix: prefix} do
    migrate(UpV1, prefix)
    assert Migration.migrated_version!(Repo, prefix) == 1

    migrate(UpV2, prefix)
    assert_eval_schema(prefix)
    assert Migration.migrated_version!(Repo, prefix) == 2
    first = snapshot(prefix)

    migrate(UpV2, prefix)
    assert snapshot(prefix) == first
    assert Migration.migrated_version!(Repo, prefix) == 2

    migrate(DownV2, prefix)
    assert tables(prefix) == ["cupel_spans"]
    assert Migration.migrated_version!(Repo, prefix) == 1

    migrate(DownV2, prefix)
    assert tables(prefix) == ["cupel_spans"]
    assert Migration.migrated_version!(Repo, prefix) == 1

    migrate(UpV2, prefix)
    assert_eval_schema(prefix)
    assert snapshot(prefix) == first
    assert Migration.migrated_version!(Repo, prefix) == 2
  end

  # TC-1.13.1: every statement of version 2 is idempotent, not only skipped by the version check.
  test "running version 2's statements twice succeeds and changes nothing", %{prefix: prefix} do
    migrate(UpV1, prefix)
    migrate(RawV2, prefix)
    first = snapshot(prefix)

    migrate(RawV2, prefix)
    assert snapshot(prefix) == first
  end

  test "up(version: 2) on an empty schema applies version 1 then version 2", %{prefix: prefix} do
    migrate(UpV2, prefix)
    assert_eval_schema(prefix)
    assert Migration.migrated_version!(Repo, prefix) == 2
  end

  test "down(version: 1) from version 2 removes every Cupel table", %{prefix: prefix} do
    migrate(UpV2, prefix)
    migrate(DownV1, prefix)
    assert tables(prefix) == []
    assert Migration.migrated_version!(Repo, prefix) == 0
  end

  test "the current version includes version 2" do
    assert Migration.current_version() >= 2
  end
end
