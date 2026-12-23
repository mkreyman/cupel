defmodule Cupel.MigrationV4Test do
  # #17 item 1: version 4 adds the prompt-cache token columns to a table that holds rows.
  use Cupel.DataCase, async: true

  alias Cupel.Migration
  alias Cupel.Migration.V4

  @columns ["cache_read_tokens", "cache_write_tokens"]

  defmodule UpV2 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 2, prefix: prefix())
  end

  # Version 4's own statements: V3 cannot build its indexes beside rows in the sandbox's
  # transaction.
  defmodule RawV4 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: V4.up(%{prefix: prefix()})
  end

  defmodule RawDownV4 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: V4.down(%{prefix: prefix()})
  end

  defmodule UpV4 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 4, prefix: prefix())
  end

  defmodule DownV4 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.down(version: 4, prefix: prefix())
  end

  setup do
    prefix = "cupel_v4_#{System.unique_integer([:positive])}"
    Repo.query!(~s(CREATE SCHEMA "#{prefix}"))
    %{prefix: prefix}
  end

  defp migrate(module, prefix) do
    version = 99_100_000_000_000 + System.unique_integer([:positive, :monotonic])
    # No table lock: the sandbox has one connection (see Cupel.MigrationTest).
    Ecto.Migrator.up(Repo, version, module, prefix: prefix, log: false, migration_lock: false)
  end

  defp cache_columns(prefix) do
    Repo.query!(
      """
      SELECT column_name, data_type, is_nullable FROM information_schema.columns
      WHERE table_schema = $1 AND table_name = 'cupel_spans' AND column_name = ANY($2)
      ORDER BY column_name
      """,
      [prefix, @columns]
    ).rows
  end

  test "adds the nullable columns beside existing rows, twice without harm", %{prefix: prefix} do
    migrate(UpV2, prefix)

    Repo.query!(~s"""
    INSERT INTO "#{prefix}".cupel_spans (trace_id, span_id, kind, name, status, started_at)
    VALUES ('t', 's', 'llm', 'n', 'ok', now())
    """)

    assert cache_columns(prefix) == []

    for _ <- 1..2 do
      assert :ok = migrate(RawV4, prefix)
      assert cache_columns(prefix) == for(column <- @columns, do: [column, "integer", "YES"])
    end

    assert Repo.query!(~s[SELECT cache_read_tokens FROM "#{prefix}".cupel_spans]).rows == [[nil]]

    for _ <- 1..2 do
      assert :ok = migrate(RawDownV4, prefix)
      assert cache_columns(prefix) == []
    end
  end

  test "down succeeds when the tables are already gone", %{prefix: prefix} do
    assert :ok = migrate(DownV4, prefix)
  end

  test "up and down record versions 4 and 3", %{prefix: prefix} do
    migrate(UpV4, prefix)
    assert Migration.migrated_version!(Repo, prefix) == 4
    assert Migration.current_version() == 4
    assert length(cache_columns(prefix)) == 2

    migrate(DownV4, prefix)
    assert Migration.migrated_version!(Repo, prefix) == 3
    assert cache_columns(prefix) == []
  end
end
