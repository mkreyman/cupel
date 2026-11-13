defmodule Cupel.MCP.Tools.Dev do
  @moduledoc false

  # The dev-mount SQL tools (US-1.21): describe_tables and query_sql. Cupel.MCP.Tools lists
  # them only on a dev mount (allow_dev in :dev, where every viewer already sees every
  # scope), so raw SQL bypasses no scope filter. The guard is the transaction, not a table
  # filter: query_sql runs the statement as a subquery inside a READ ONLY transaction with
  # the instance's statement_timeout and search_path, then always rolls back. Postgres
  # refuses a write or DDL statement as a subquery, and the outer LIMIT bounds what it
  # sends to limit + 1 rows.

  alias Cupel.MCP.Tools
  alias Cupel.Store

  @one_statement "Send one SQL statement at a time."
  @empty "Send one SQL statement; this one is empty."

  @doc "describe_tables and query_sql."
  @spec tools() :: [Tools.tool()]
  def tools do
    [
      %{
        name: "describe_tables",
        description:
          "Cupel's tables (cupel_*) with their columns (name, type, nullable) and indexes. " <>
            "Dev server only.",
        inputSchema: Tools.object(%{}),
        handler: {__MODULE__, :describe_tables},
        list_key: :tables
      },
      %{
        name: "query_sql",
        description:
          "Run one read-only SQL SELECT over Cupel's tables (cupel_spans) and get columns " <>
            "and rows. Writes are refused. Dev server only; load_guide topic sql has the " <>
            "columns and examples.",
        inputSchema:
          Tools.object(
            %{
              "sql" => %{type: "string", description: "One SELECT statement."},
              "limit" => %{type: "integer", minimum: 1, maximum: 500, default: 100}
            },
            ["sql"]
          ),
        handler: {__MODULE__, :query_sql},
        list_key: :rows
      }
    ]
  end

  ## describe_tables

  @columns """
  SELECT table_name, column_name, data_type, is_nullable = 'YES'
  FROM information_schema.columns
  WHERE table_schema = $1 AND left(table_name, 6) = 'cupel_'
  ORDER BY table_name, ordinal_position
  """

  @indexes """
  SELECT tablename, indexname, indexdef
  FROM pg_indexes
  WHERE schemaname = $1 AND left(tablename, 6) = 'cupel_'
  ORDER BY tablename, indexname
  """

  @doc false
  @spec describe_tables(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def describe_tables(_args, %{config: config}) do
    %{repo: repo, prefix: prefix, dashboard_query_timeout: ms} = config

    Store.guard(fn ->
      columns = repo.query!(@columns, [prefix], timeout: ms, log: false).rows
      indexes = repo.query!(@indexes, [prefix], timeout: ms, log: false).rows
      {:ok, %{prefix: prefix, tables: tables(columns, indexes)}}
    end)
    |> case do
      {:ok, _payload} = ok -> ok
      error -> Tools.store_error(error, :no_range)
    end
  end

  defp tables(columns, indexes) do
    by_table = Enum.group_by(indexes, &hd/1, fn [_, name, definition] -> {name, definition} end)

    columns
    |> Enum.chunk_by(&hd/1)
    |> Enum.map(fn [[table | _] | _] = rows ->
      %{
        name: table,
        columns:
          for(
            [_, name, type, nullable] <- rows,
            do: %{name: name, type: type, nullable: nullable}
          ),
        indexes:
          for(
            {name, definition} <- Map.get(by_table, table, []),
            do: %{name: name, definition: definition}
          )
      }
    end)
  end

  ## query_sql

  @doc false
  @spec query_sql(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def query_sql(%{"sql" => sql, "limit" => limit}, %{config: config}) do
    case statement(sql) do
      {:ok, body} ->
        if String.trim(body) == "", do: {:tool_error, @empty}, else: run(body, limit, config)

      :many ->
        {:tool_error, @one_statement}
    end
  end

  defp run(body, limit, config) do
    %{repo: repo, prefix: prefix, dashboard_query_timeout: ms} = config
    # The newlines keep a trailing -- comment in `body` from swallowing the closing paren.
    wrapped = "SELECT * FROM (\n" <> body <> "\n) AS cupel_q LIMIT #{limit + 1}"

    result =
      Store.guard(fn ->
        repo.transaction(
          fn ->
            repo.query!("SET TRANSACTION READ ONLY", [], timeout: ms, log: false)
            repo.query!("SET LOCAL statement_timeout = #{ms}", [], timeout: ms, log: false)

            repo.query!(
              "SET LOCAL search_path TO #{Cupel.Migration.quote_ident(prefix)}, public",
              [],
              timeout: ms,
              log: false
            )

            repo.rollback(select(repo, wrapped, ms))
          end,
          timeout: ms + 2_000
        )
      end)

    case result do
      {:error, {:rows, %{columns: columns, rows: rows}}} -> {:ok, payload(columns, rows, limit)}
      {:error, {:postgres, message}} -> {:tool_error, message}
      error -> Tools.store_error(error, :no_range)
    end
  end

  # A Postgres error in the statement (a write in a read-only transaction, an unknown
  # column) is the agent's to read; a cancelled statement or a lost connection is raised,
  # so Store.guard/1 turns it into :timeout or :unavailable.
  defp select(repo, sql, ms) do
    case repo.query(sql, [], timeout: ms + 1_000, log: false) do
      {:ok, result} ->
        {:rows, result}

      {:error, %Postgrex.Error{postgres: %{code: code}} = error} when code != :query_canceled ->
        {:postgres, Exception.message(error)}

      {:error, error} ->
        raise error
    end
  end

  defp payload(columns, rows, limit) do
    {rows, truncated?} =
      if length(rows) > limit, do: {Enum.take(rows, limit), true}, else: {rows, false}

    rows = Enum.map(rows, fn row -> Enum.map(row, &value/1) end)
    base = %{columns: columns || [], rows: rows, row_count: length(rows)}
    if truncated?, do: Map.put(base, :truncated, true), else: base
  end

  @doc false
  # A database value as JSON can hold it: Decimal as a string, dates and times as ISO 8601,
  # a 16-byte binary that is not text as a hyphenated uuid, and anything else Jason cannot
  # encode (an interval, non-UTF-8 bytes, a point) as inspect/1.
  @spec value(term()) :: term()
  def value(%Decimal{} = decimal),
    do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  def value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def value(%Date{} = value), do: Date.to_iso8601(value)
  def value(%Time{} = value), do: Time.to_iso8601(value)
  def value(%{__struct__: _} = other), do: inspect(other)
  def value(map) when is_map(map), do: Map.new(map, fn {k, v} -> {key(k), value(v)} end)
  def value(list) when is_list(list), do: Enum.map(list, &value/1)

  def value(binary) when is_binary(binary) do
    cond do
      String.valid?(binary) -> binary
      byte_size(binary) == 16 -> uuid(binary)
      true -> inspect(binary)
    end
  end

  def value(other) when is_number(other) or is_boolean(other) or is_nil(other), do: other
  def value(other) when is_atom(other), do: Atom.to_string(other)
  def value(other), do: inspect(other)

  defp key(key) when is_binary(key), do: key
  defp key(key), do: inspect(key)

  defp uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>) do
    [a, b, c, d, e] |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end

  ## The statement splitter

  @doc false
  # {:ok, sql without its one trailing ;} when `sql` holds one statement, :many when a ;
  # outside quotes and comments is followed by anything but whitespace and comments. It
  # knows single quotes (with E'' escapes), double quotes, dollar quotes, -- and nested /* */
  # comments; it only decides whether a second statement exists, Postgres parses the rest.
  @spec statement(String.t()) :: {:ok, String.t()} | :many
  def statement(sql), do: scan(sql, sql, 0, nil)

  defp scan(<<>>, sql, _offset, _prev), do: {:ok, sql}

  defp scan(<<"--", rest::binary>>, sql, offset, _prev),
    do: resume(skip_line(rest), rest, sql, offset + 2)

  defp scan(<<"/*", rest::binary>>, sql, offset, _prev),
    do: resume(skip_block(rest, 1, 0), rest, sql, offset + 2)

  # E'...' is an escape string only when the E is a token of its own. In date'...' or
  # x.e'...' the e ends a name, and the literal is a plain one with no backslash escapes.
  defp scan(<<e, "'", rest::binary>>, sql, offset, prev) when e in [?E, ?e] do
    if identifier_char?(prev) or prev == ?.,
      do: resume(skip_to(rest, "'"), rest, sql, offset + 2),
      else: resume(skip_escaped(rest, 0), rest, sql, offset + 2)
  end

  defp scan(<<"'", rest::binary>>, sql, offset, _prev),
    do: resume(skip_to(rest, "'"), rest, sql, offset + 1)

  defp scan(<<"\"", rest::binary>>, sql, offset, _prev),
    do: resume(skip_to(rest, "\""), rest, sql, offset + 1)

  defp scan(<<"$", _::binary>> = rest, sql, offset, prev) do
    case dollar_tag(rest, prev) do
      nil ->
        <<_, after_dollar::binary>> = rest
        scan(after_dollar, sql, offset + 1, ?$)

      tag ->
        size = byte_size(tag)
        <<_::binary-size(^size), body::binary>> = rest
        resume(skip_to(body, tag), body, sql, offset + size)
    end
  end

  defp scan(<<";", rest::binary>>, sql, offset, _prev) do
    if trivia?(rest), do: {:ok, binary_part(sql, 0, offset)}, else: :many
  end

  defp scan(<<char, rest::binary>>, sql, offset, _prev), do: scan(rest, sql, offset + 1, char)

  # `skipped` bytes of `rest` were a quote or comment body; nil means it never closed, so
  # the rest of the text is inside it and there is no second statement.
  defp resume(nil, _rest, sql, _offset), do: {:ok, sql}

  defp resume(skipped, rest, sql, offset) do
    <<_::binary-size(^skipped), after_skip::binary>> = rest
    scan(after_skip, sql, offset + skipped, nil)
  end

  # Bytes up to and including the first `closing`.
  defp skip_to(rest, closing) do
    case :binary.match(rest, closing) do
      {at, size} -> at + size
      :nomatch -> nil
    end
  end

  defp skip_line(rest) do
    case :binary.match(rest, "\n") do
      {at, 1} -> at + 1
      :nomatch -> byte_size(rest)
    end
  end

  defp skip_block(_rest, 0, count), do: count
  defp skip_block(<<>>, _depth, _count), do: nil

  defp skip_block(<<"*/", rest::binary>>, depth, count),
    do: skip_block(rest, depth - 1, count + 2)

  defp skip_block(<<"/*", rest::binary>>, depth, count),
    do: skip_block(rest, depth + 1, count + 2)

  defp skip_block(<<_, rest::binary>>, depth, count), do: skip_block(rest, depth, count + 1)

  defp skip_escaped(<<>>, _count), do: nil
  defp skip_escaped(<<"\\", _, rest::binary>>, count), do: skip_escaped(rest, count + 2)
  defp skip_escaped(<<"''", rest::binary>>, count), do: skip_escaped(rest, count + 2)
  defp skip_escaped(<<"'", _::binary>>, count), do: count + 1
  defp skip_escaped(<<_, rest::binary>>, count), do: skip_escaped(rest, count + 1)

  # $tag$ or $$ opens a dollar quote, unless the $ continues an identifier (foo$bar) or is
  # a parameter ($1).
  defp dollar_tag(rest, prev) do
    if identifier_char?(prev) do
      nil
    else
      case Regex.run(~r/\A\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$/, rest) do
        [tag] -> tag
        nil -> nil
      end
    end
  end

  defp identifier_char?(nil), do: false

  defp identifier_char?(char),
    do: char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?$] or char > 127

  # Only whitespace and comments.
  defp trivia?(<<>>), do: true
  defp trivia?(<<char, rest::binary>>) when char in [?\s, ?\t, ?\n, ?\r, ?\f], do: trivia?(rest)

  defp trivia?(<<"--", rest::binary>>) do
    skipped = skip_line(rest)
    <<_::binary-size(^skipped), after_skip::binary>> = rest
    trivia?(after_skip)
  end

  defp trivia?(<<"/*", rest::binary>>) do
    case skip_block(rest, 1, 0) do
      nil ->
        true

      skipped ->
        <<_::binary-size(^skipped), after_skip::binary>> = rest
        trivia?(after_skip)
    end
  end

  defp trivia?(_rest), do: false
end
