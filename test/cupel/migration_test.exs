defmodule Cupel.MigrationTest do
  use Cupel.DataCase, async: true

  alias Cupel.Migration

  defmodule Up do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 1, prefix: prefix())
  end

  defmodule Down do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.down(version: 1, prefix: prefix())
  end

  # Calls Cupel.Migration.V1 directly, skipping the installed-version check, so a repeat
  # really re-runs every statement of version 1.
  defmodule RawV1 do
    @moduledoc false
    use Ecto.Migration
    alias Cupel.Migration.V1
    @spec up() :: :ok
    def up, do: V1.up(%{prefix: prefix()})
  end

  # Installs into a schema that does not exist yet; schema_migrations stays in public.
  defmodule SiblingPrefix do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(prefix: "cupel_new_prefix_test")
  end

  setup do
    prefix = "sl_mig_#{System.unique_integer([:positive])}"
    Repo.query!(~s(CREATE SCHEMA IF NOT EXISTS "#{prefix}"))
    %{prefix: prefix}
  end

  # A fresh version number per call, so Ecto.Migrator never answers :already_up, above the
  # test harness's own migration so the migrator does not warn about ordering. The
  # migrator's table lock holds a transaction in this process while a Task runs the
  # migration, and the sandbox has one connection, so the lock is off (migration_lock: false).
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

  defp columns(prefix) do
    Repo.query!(
      """
      SELECT column_name, data_type, is_nullable, column_default, numeric_precision, numeric_scale
      FROM information_schema.columns
      WHERE table_schema = $1 AND table_name = 'cupel_spans'
      ORDER BY ordinal_position
      """,
      [prefix]
    ).rows
  end

  defp indexes(prefix) do
    Repo.query!(
      "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = $1 AND tablename = 'cupel_spans' ORDER BY indexname",
      [prefix]
    ).rows
  end

  # TC-1.2.1
  test "up(version: 1) builds the table, indexes and version comment", %{prefix: prefix} do
    assert Migration.migrated_version!(Repo, prefix) == 0

    migrate(Up, prefix)

    cols = for [name, type, nullable | _] <- columns(prefix), do: {name, type, nullable}

    assert cols == [
             {"id", "bigint", "NO"},
             {"trace_id", "text", "NO"},
             {"span_id", "text", "NO"},
             {"parent_span_id", "text", "YES"},
             {"scope", "text", "YES"},
             {"kind", "text", "NO"},
             {"name", "text", "NO"},
             {"model", "text", "YES"},
             {"provider", "text", "YES"},
             {"input", "jsonb", "YES"},
             {"output", "jsonb", "YES"},
             {"input_tokens", "integer", "YES"},
             {"output_tokens", "integer", "YES"},
             {"cost", "numeric", "YES"},
             {"status", "text", "NO"},
             {"error", "text", "YES"},
             {"started_at", "timestamp with time zone", "NO"},
             {"duration_us", "bigint", "YES"},
             {"attributes", "jsonb", "NO"},
             {"inserted_at", "timestamp with time zone", "NO"}
           ]

    by_name = Map.new(columns(prefix), fn [name | rest] -> {name, rest} end)
    assert [_, _, "nextval" <> _, _, _] = by_name["id"]
    assert [_, _, _, 20, 10] = by_name["cost"]
    assert [_, _, "'{}'::jsonb", _, _] = by_name["attributes"]
    assert [_, _, "now()", _, _] = by_name["inserted_at"]

    assert [pk] =
             Repo.query!(
               """
               SELECT a.attname FROM pg_index i
               JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
               WHERE i.indrelid = $1::text::regclass AND i.indisprimary
               """,
               ["#{prefix}.cupel_spans"]
             ).rows

    assert pk == ["id"]

    # AC-1.2.3
    defs = Map.new(indexes(prefix), fn [name, definition] -> {name, definition} end)
    assert defs["cupel_spans_trace_id_span_id_index"] =~ "UNIQUE INDEX"
    assert defs["cupel_spans_trace_id_span_id_index"] =~ "(trace_id, span_id)"
    assert defs["cupel_spans_scope_started_at_index"] =~ "(scope, started_at)"
    assert defs["cupel_spans_started_at_index"] =~ "(started_at)"
    # G21: Store.usage/1 reads kind = $1 AND started_at >= $2.
    assert defs["cupel_spans_kind_started_at_index"] =~ "(kind, started_at)"
    assert map_size(defs) == 5

    # AC-1.2.6
    assert Migration.migrated_version!(Repo, prefix) == 1

    assert Repo.query!("SELECT obj_description($1::text::regclass, 'pg_class')", [
             "#{prefix}.cupel_spans"
           ]).rows == [["1"]]
  end

  # TC-1.2.3
  test "up, up, down, down each succeed and the second up changes nothing", %{prefix: prefix} do
    migrate(Up, prefix)
    snapshot = {columns(prefix), indexes(prefix)}

    migrate(Up, prefix)
    assert {columns(prefix), indexes(prefix)} == snapshot
    assert Migration.migrated_version!(Repo, prefix) == 1

    migrate(Down, prefix)
    assert columns(prefix) == []
    assert indexes(prefix) == []
    assert Migration.migrated_version!(Repo, prefix) == 0

    migrate(Down, prefix)
    assert Migration.migrated_version!(Repo, prefix) == 0
  end

  # TC-1.2.3: every statement of version 1 is idempotent, not only skipped by the version check.
  test "running version 1's statements twice succeeds and changes nothing", %{prefix: prefix} do
    migrate(RawV1, prefix)
    snapshot = {columns(prefix), indexes(prefix)}

    migrate(RawV1, prefix)
    assert {columns(prefix), indexes(prefix)} == snapshot
  end

  test "up creates a prefix schema that does not exist yet" do
    # Ecto refuses a table prefix that differs from the migrator's, so the migrator runs
    # without one; the sandbox rolls the new schema and the schema_migrations row back.
    migrate(SiblingPrefix, nil)
    # With no :version, up applies every version this release ships.
    assert Migration.migrated_version!(Repo, "cupel_new_prefix_test") ==
             Migration.current_version()
  end

  test "migrated_version!/2 is 0 for a table without a version comment", %{prefix: prefix} do
    Repo.query!(~s[CREATE TABLE "#{prefix}".cupel_spans (id bigint)])
    assert Migration.migrated_version!(Repo, prefix) == 0

    Repo.query!(~s[COMMENT ON TABLE "#{prefix}".cupel_spans IS 'not a number'])
    assert Migration.migrated_version!(Repo, prefix) == 0
  end

  test "up and down refuse a version Cupel does not have" do
    assert_raise ArgumentError, ~r/version/, fn -> Migration.up(version: 99) end
    assert_raise ArgumentError, ~r/version/, fn -> Migration.down(version: 0) end
  end

  # Hardening #11 item 37: the prefix is interpolated into DDL and a dollar-quoted block,
  # so only a plain identifier is accepted, before anything runs.
  test "up and down refuse a prefix that is not a plain identifier" do
    for bad <- ["a$$b", ~s(a"b), "a b", "1abc", "a-b", "", String.duplicate("a", 64), :public] do
      assert_raise ArgumentError, ~r/:prefix must match/, fn -> Migration.up(prefix: bad) end
      assert_raise ArgumentError, ~r/:prefix must match/, fn -> Migration.down(prefix: bad) end
    end
  end
end
