defmodule Cupel.Migration do
  @moduledoc """
  Creates and removes Cupel's tables in the host's database, from the host's own Ecto
  migrations. Generate one migration per Cupel version and call `up/1` and `down/1` from
  its `up/0` and `down/0` (not from `change/0`, which cannot reverse them):

      defmodule MyApp.Repo.Migrations.AddCupel do
        use Ecto.Migration
        def up, do: Cupel.Migration.up(version: 2)
        def down, do: Cupel.Migration.down(version: 1)
      end

  Version 1 creates `cupel_spans`; version 2 adds the eval tables (`cupel_datasets`,
  `cupel_examples`, `cupel_experiments`, `cupel_results`). Every version is idempotent, so
  applying an applied version is harmless. `:prefix` (default `"public"`) puts the tables
  in another schema; it must be a plain schema name matching `^[A-Za-z_][A-Za-z0-9_]{0,62}$`,
  and anything else raises `ArgumentError` before a statement runs.

  Version 3 adds two partial indexes on root spans, which the trace list reads, and builds
  them `CONCURRENTLY` so a large `cupel_spans` keeps taking inserts meanwhile. That cannot
  run in a transaction, so the migration that applies version 3 must disable both the DDL
  transaction and the migration lock:

      defmodule MyApp.Repo.Migrations.UpgradeCupelV3 do
        use Ecto.Migration
        @disable_ddl_transaction true
        @disable_migration_lock true
        def up, do: Cupel.Migration.up(version: 3)
        def down, do: Cupel.Migration.down(version: 3)
      end

  Without them, version 3 still builds on an empty `cupel_spans` (a first install) and
  raises `ArgumentError` naming the two attributes when the table holds rows.

  Version 4 adds the nullable columns `cache_read_tokens` and `cache_write_tokens` to
  `cupel_spans`, which rewrites no row. Cupel writes and reads both columns, so apply it
  before the release that needs it starts: until then no span is stored and the dashboard
  reads as unavailable.
  """

  # The host generates one migration per Cupel version and calls these functions from its
  # own `def up` and `def down` (never from `change`, which cannot reverse these forms):
  #
  #     defmodule MyApp.Repo.Migrations.AddCupel do
  #       use Ecto.Migration
  #       def up, do: Cupel.Migration.up(version: 1)
  #       def down, do: Cupel.Migration.down(version: 1)
  #     end
  #
  # A later release adds a second host migration calling up(version: 2) and
  # down(version: 2): up applies V2 after V1, and down(version: 2) removes V2 only.
  #
  # The installed version is the comment on cupel_spans, so every node reads the same
  # answer and it always names the highest version whose tables exist. Every version
  # module is idempotent, so applying an applied version is harmless.

  use Ecto.Migration

  @current_version 4
  @versions %{
    1 => Cupel.Migration.V1,
    2 => Cupel.Migration.V2,
    3 => Cupel.Migration.V3,
    4 => Cupel.Migration.V4
  }
  @prefix_format "^[A-Za-z_][A-Za-z0-9_]{0,62}$"

  @doc "The newest migration version this release of Cupel ships."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc """
  Applies every version after the installed one up to `opts[:version]` (default the
  current version) in `opts[:prefix]` (default `"public"`). Call it from a migration's `up/0`.
  Raises `ArgumentError` on a version Cupel does not have.
  """
  @spec up(keyword()) :: :ok
  def up(opts \\ []) do
    %{version: version, prefix: prefix} = opts = options!(opts, @current_version)
    installed = migrated_version!(repo(), prefix)

    if installed < version do
      for v <- (installed + 1)..version//1 do
        :ok = Map.fetch!(@versions, v).up(opts)
        record_version(prefix, v)
      end
    end

    :ok
  end

  @doc """
  Removes every version from the installed one down to and including `opts[:version]`
  (default 1) in `opts[:prefix]`. Call it from a migration's `down/0`. Running it again
  after the versions are gone succeeds.
  """
  @spec down(keyword()) :: :ok
  def down(opts \\ []) do
    %{version: version, prefix: prefix} = opts = options!(opts, 1)
    installed = migrated_version!(repo(), prefix)

    for v <- max(installed, version)..version//-1 do
      :ok = Map.fetch!(@versions, v).down(opts)
    end

    if version > 1 and installed >= version, do: record_version(prefix, version - 1)

    :ok
  end

  @doc """
  The Cupel version installed in `prefix`: the integer comment on `cupel_spans`, or 0 when
  the table does not exist or carries no version. Raises the repo's error when the query
  fails (the database is down, the repo is not started), as a migration step should.
  """
  @spec migrated_version!(module(), String.t()) :: non_neg_integer()
  def migrated_version!(repo, prefix \\ "public") do
    query = """
    SELECT pg_catalog.obj_description(c.oid, 'pg_class')
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relname = 'cupel_spans' AND n.nspname = $1
    """

    case repo.query!(query, [prefix], log: false) do
      %{rows: [[comment]]} when is_binary(comment) ->
        case Integer.parse(comment) do
          {version, ""} when version >= 0 -> version
          _ -> 0
        end

      _ ->
        0
    end
  end

  @doc false
  # Quotes `name` as a Postgres identifier; the version modules use it for the prefix.
  @spec quote_ident(String.t()) :: String.t()
  def quote_ident(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  defp record_version(prefix, version) do
    execute("COMMENT ON TABLE #{quote_ident(prefix)}.cupel_spans IS '#{version}'")
  end

  defp options!(opts, default_version) do
    version = Keyword.get(opts, :version, default_version)
    prefix = Keyword.get(opts, :prefix, "public")

    unless is_integer(version) and Map.has_key?(@versions, version) do
      raise ArgumentError,
            "Cupel.Migration :version must be an integer from 1 to #{@current_version}, got: #{inspect(version)}"
    end

    unless prefix?(prefix) do
      raise ArgumentError,
            "Cupel.Migration :prefix must match #{@prefix_format} " <>
              "(a plain schema name), got: #{inspect(prefix)}"
    end

    %{version: version, prefix: prefix}
  end

  @doc false
  # The rule a prefix follows, as text for error messages.
  @spec prefix_format() :: String.t()
  def prefix_format, do: @prefix_format

  @doc false
  # True for a prefix Cupel accepts: a plain Postgres identifier, at most 63 bytes. The
  # prefix is interpolated into DDL and into a dollar-quoted block (V2), so quoting alone
  # is not enough; Cupel.Config checks the same rule at start.
  @spec prefix?(term()) :: boolean()
  def prefix?(prefix),
    do: is_binary(prefix) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/, prefix)
end
