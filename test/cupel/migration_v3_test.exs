defmodule Cupel.MigrationV3Test do
  # Hardening #11 items 20 and 39: version 3 adds partial indexes on root spans, built
  # CONCURRENTLY so a large cupel_spans keeps taking the writer's inserts. CONCURRENTLY
  # cannot run in a transaction, so these tests use Cupel.Test.DirectRepo (no sandbox) in a
  # schema of their own, dropped at the end of each test.
  use ExUnit.Case, async: true

  alias Cupel.Migration
  alias Cupel.Test.DirectRepo
  alias Cupel.Test.Repo, as: TestRepo

  # The documented host migration for version 3.
  defmodule UpV3 do
    @moduledoc false
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 3, prefix: prefix())
  end

  defmodule UpV2 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 2, prefix: prefix())
  end

  # Version 3 in the host's default DDL transaction.
  defmodule UpV3InTransaction do
    @moduledoc false
    use Ecto.Migration
    @disable_migration_lock true
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 3, prefix: prefix())
  end

  # Runs V3's statements directly, skipping the installed-version check.
  defmodule RawV3 do
    @moduledoc false
    use Ecto.Migration
    alias Cupel.Migration.V3
    @disable_ddl_transaction true
    @disable_migration_lock true
    @spec up() :: :ok
    def up, do: V3.up(%{prefix: prefix()})
  end

  defmodule DownV3 do
    @moduledoc false
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true
    @spec up() :: :ok
    def up, do: Cupel.Migration.down(version: 3, prefix: prefix())
  end

  @roots "cupel_spans_roots_started_at_index"
  @scope_roots "cupel_spans_roots_scope_started_at_index"

  setup do
    conn =
      Keyword.take(TestRepo.config(), [:hostname, :port, :username, :password, :database])

    start_supervised!({DirectRepo, conn ++ [pool_size: 2, log: false]})

    prefix = "cupel_v3_#{System.unique_integer([:positive])}"
    DirectRepo.query!(~s(CREATE SCHEMA "#{prefix}"))
    on_exit(fn -> drop_schema(conn, prefix) end)
    %{prefix: prefix}
  end

  # The repo is stopped by the time on_exit runs, so the schema goes through a connection
  # of its own.
  defp drop_schema(conn, prefix) do
    {:ok, pid} = Postgrex.start_link(conn)
    Postgrex.query!(pid, ~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE), [])
    GenServer.stop(pid)
  end

  defp migrate(mod, prefix) do
    Ecto.Migrator.up(
      DirectRepo,
      99_000_000_000_000 + System.unique_integer([:positive, :monotonic]),
      mod,
      prefix: prefix,
      log: false
    )
  end

  defp indexes(prefix) do
    DirectRepo.query!(
      """
      SELECT c.relname, pg_get_indexdef(i.indexrelid), i.indisvalid
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_class t ON t.oid = i.indrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = $1 AND t.relname = 'cupel_spans'
      """,
      [prefix]
    ).rows
    |> Map.new(fn [name, definition, valid?] -> {name, {definition, valid?}} end)
  end

  defp insert_span!(prefix) do
    DirectRepo.query!(~s"""
    INSERT INTO "#{prefix}".cupel_spans (trace_id, span_id, kind, name, status, started_at)
    VALUES ('t', 's', 'llm', 'n', 'ok', now())
    """)
  end

  test "version 3 builds the two partial root indexes concurrently", %{prefix: prefix} do
    assert :ok = migrate(UpV3, prefix)
    assert Migration.migrated_version!(DirectRepo, prefix) == 3

    defs = indexes(prefix)
    assert {roots, true} = defs[@roots]
    assert roots =~ "(started_at, id) WHERE (parent_span_id IS NULL)"
    assert {scope_roots, true} = defs[@scope_roots]
    assert scope_roots =~ "(scope, started_at, id) WHERE (parent_span_id IS NULL)"

    # Idempotent: the statements run again and change nothing.
    assert :ok = migrate(RawV3, prefix)
    assert indexes(prefix) == defs

    # The trace list's root count reads the partial index.
    plan =
      DirectRepo.transaction(fn ->
        DirectRepo.query!("SET LOCAL enable_seqscan = off")

        DirectRepo.query!(~s"""
        EXPLAIN SELECT count(*) FROM "#{prefix}".cupel_spans
        WHERE parent_span_id IS NULL AND started_at >= now() - interval '1 day'
        """).rows
        |> List.flatten()
        |> Enum.join("\n")
      end)

    assert {:ok, text} = plan
    assert text =~ "cupel_spans_roots_"
  end

  test "an index a failed concurrent build left invalid is rebuilt", %{prefix: prefix} do
    assert :ok = migrate(UpV3, prefix)

    DirectRepo.query!(
      "UPDATE pg_index SET indisvalid = false WHERE indexrelid = $1::text::regclass",
      [~s("#{prefix}".#{@roots})]
    )

    assert {_, false} = indexes(prefix)[@roots]
    assert :ok = migrate(RawV3, prefix)
    assert {_, true} = indexes(prefix)[@roots]
  end

  test "in a DDL transaction, version 3 builds on an empty table", %{prefix: prefix} do
    assert :ok = migrate(UpV3InTransaction, prefix)
    assert Migration.migrated_version!(DirectRepo, prefix) == 3
    assert {_, true} = indexes(prefix)[@roots]
  end

  test "in a DDL transaction, version 3 refuses a table with rows, naming the fix",
       %{prefix: prefix} do
    assert :ok = migrate(UpV2, prefix)
    insert_span!(prefix)

    assert_raise ArgumentError,
                 ~r/@disable_ddl_transaction true.*@disable_migration_lock true/s,
                 fn ->
                   migrate(UpV3InTransaction, prefix)
                 end

    assert Migration.migrated_version!(DirectRepo, prefix) == 2
    refute Map.has_key?(indexes(prefix), @roots)

    # The documented migration upgrades the same table.
    assert :ok = migrate(UpV3, prefix)
    assert {_, true} = indexes(prefix)[@roots]
  end

  test "the current version is 3" do
    assert Migration.current_version() == 3
  end

  test "down(version: 3) drops the root indexes and records version 2", %{prefix: prefix} do
    assert :ok = migrate(UpV3, prefix)
    insert_span!(prefix)

    assert :ok = migrate(DownV3, prefix)
    assert Migration.migrated_version!(DirectRepo, prefix) == 2
    refute Map.has_key?(indexes(prefix), @roots)
    refute Map.has_key?(indexes(prefix), @scope_roots)
    assert DirectRepo.query!(~s[SELECT count(*) FROM "#{prefix}".cupel_spans]).rows == [[1]]
  end
end
