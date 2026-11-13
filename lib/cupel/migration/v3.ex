defmodule Cupel.Migration.V3 do
  @moduledoc false

  # Version 3 (hardening #11 items 20 and 39): two partial indexes on root spans, the rows
  # the trace list reads and counts (Cupel.Store.traces_query/2: parent_span_id IS NULL,
  # newest first, optionally by scope). The predicate is a literal IS NULL, so a generic
  # plan still matches it (unlike a parameter; see V1's kind index).
  #
  # The indexes are built CONCURRENTLY so a large cupel_spans keeps taking the writer's
  # inserts. CONCURRENTLY cannot run in a transaction, so the host migration that applies
  # version 3 sets @disable_ddl_transaction true and @disable_migration_lock true. In a
  # transaction (a host that left them out) the indexes are built plainly when cupel_spans
  # is empty, as on a first install, and refused with an ArgumentError naming the two
  # attributes when it holds rows, since a plain build would block inserts until it ends.
  #
  # A concurrent build that fails leaves an INVALID index, which IF NOT EXISTS would then
  # skip forever, so an invalid one of ours is dropped first. Every statement is
  # idempotent. down drops the indexes plainly (fast, and allowed in a transaction).

  use Ecto.Migration

  import Cupel.Migration, only: [quote_ident: 1]

  @indexes [
    {:cupel_spans_roots_started_at_index, [:started_at, :id]},
    {:cupel_spans_roots_scope_started_at_index, [:scope, :started_at, :id]}
  ]
  @where "parent_span_id IS NULL"

  @doc "Builds the partial root indexes on `prefix`.cupel_spans."
  @spec up(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def up(%{prefix: prefix}) do
    # Runs the earlier versions' queued commands, so the table exists and its rows count.
    flush()
    concurrently = not repo().in_transaction?()

    if not concurrently and rows?(prefix) do
      raise ArgumentError,
            "Cupel.Migration version 3 builds indexes on cupel_spans CONCURRENTLY, which " <>
              "cannot run in a transaction. Add @disable_ddl_transaction true and " <>
              "@disable_migration_lock true to the migration that applies version 3."
    end

    for name <- invalid_indexes(prefix) do
      drop_if_exists index(:cupel_spans, [],
                       name: name,
                       prefix: prefix,
                       concurrently: concurrently
                     )
    end

    for {name, columns} <- @indexes do
      create_if_not_exists index(:cupel_spans, columns,
                             name: name,
                             where: @where,
                             prefix: prefix,
                             concurrently: concurrently
                           )
    end

    :ok
  end

  @doc "Drops the partial root indexes from `prefix`.cupel_spans."
  @spec down(%{required(:prefix) => String.t(), optional(atom()) => term()}) :: :ok
  def down(%{prefix: prefix}) do
    for {name, _columns} <- @indexes do
      drop_if_exists index(:cupel_spans, [], name: name, prefix: prefix)
    end

    :ok
  end

  defp rows?(prefix) do
    %{rows: [[rows?]]} =
      repo().query!(
        "SELECT EXISTS (SELECT 1 FROM #{quote_ident(prefix)}.cupel_spans)",
        [],
        log: false
      )

    rows?
  end

  defp invalid_indexes(prefix) do
    names = Enum.map(@indexes, fn {name, _} -> Atom.to_string(name) end)

    %{rows: rows} =
      repo().query!(
        """
        SELECT c.relname
        FROM pg_catalog.pg_index i
        JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = ANY($2) AND NOT i.indisvalid
        """,
        [prefix, names],
        log: false
      )

    invalid = List.flatten(rows)
    for {name, _} <- @indexes, Atom.to_string(name) in invalid, do: name
  end
end
