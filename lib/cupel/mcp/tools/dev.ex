defmodule Cupel.MCP.Tools.Dev do
  @moduledoc false

  # The dev-mount SQL tools (US-1.21): describe_tables and query_sql. Cupel.MCP.Tools lists
  # them only on a dev mount (allow_dev in :dev, where every viewer already sees every
  # scope), so raw SQL bypasses no scope filter. The guard is the transaction, not a table
  # filter: query_sql runs the statement as a subquery inside a READ ONLY transaction with
  # the instance's statement_timeout and search_path, then always rolls back. Postgres
  # refuses a write or DDL statement as a subquery, and the outer LIMIT bounds what it
  # sends to limit + 1 rows. With :query_sql_repo the same transaction runs on a connection
  # logged in as a restricted role, so PostgreSQL refuses what the checks here might miss.

  alias Cupel.MCP.Tools
  alias Cupel.Store

  @one_statement "Send one SQL statement at a time."
  @empty "Send one SQL statement; this one is empty."
  @content_off "query_sql is off because Cupel runs with mcp_include_content: false and " <>
                 "its rows hold span content. Start Cupel with mcp_include_content: true " <>
                 "to use it; describe_tables and the other tools work without it."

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
          "Run one read-only SQL SELECT over Cupel's tables (cupel_*) and get columns " <>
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
    with :ok <- content_allowed(config),
         {:ok, body} <- one_statement(sql),
         {:ok, code} <- allowed_text(body) do
      run(body, code, limit, config)
    end
  end

  # Hardening #11 item 29: a row of cupel_spans is span content (input, output, error,
  # attributes), which every other tool leaves out unless the host turns content on.
  defp content_allowed(%{mcp_include_content: true}), do: :ok
  defp content_allowed(_config), do: {:tool_error, @content_off}

  defp one_statement(sql) do
    case statement(sql) do
      {:ok, body} -> if String.trim(body) == "", do: {:tool_error, @empty}, else: {:ok, body}
      :many -> {:tool_error, @one_statement}
    end
  end

  # G8 and hardening #11 items 26, 27 and 30: what query_sql may read and call. DESIGN says
  # "read-only SQL over Cupel's tables", and the READ ONLY transaction alone stops neither
  # reads nor what survives its rollback: a session advisory lock, a replication slot, reset
  # statistics. A deny list of such functions leaked the next one, so calls go through an
  # allow list. Each check refuses with a tool error naming what it refused:
  #
  #   1. before any query, on the text outside strings and comments: no U&"..." identifier
  #      (its escapes spell any name), and every name written before a "(" is a function
  #      on @allowed, a keyword or type name that takes a "(" (@keywords), or a column list
  #      after AS, WITH or RECURSIVE (an alias or a CTE, not a call);
  #   2. before the statement is planned, from the catalogs: no called name resolves
  #      outside pg_catalog; no name after a "." is a function off the allow list
  #      (attribute notation calls a one-argument function: (42::bigint).pg_advisory_lock);
  #      no operator written in the text is one of the prefix schema's (a host operator runs
  #      host code, at plan time when it folds, and an inlined SQL one leaves no trace in the
  #      plan); no name in the text is a type whose input, cast or domain check calls a
  #      function outside pg_catalog;
  #   3. EXPLAIN (VERBOSE) of the statement reads only relations named cupel_* in the
  #      instance's prefix: the plan names each relation it scans with its schema, after
  #      views are expanded, so pg_catalog, information_schema (views over pg_catalog) and
  #      the host's tables are all refused however the statement spells them; and checks 1
  #      and 2 run again over the plan's expressions.
  #
  # The search_path is the prefix alone (pg_catalog stays implicitly first, and pg_temp is
  # never searched for functions or operators), so an unqualified name finds Cupel's table,
  # a built-in, or something in the prefix that check 2 sees.
  # Not on the list (hardening #11 item 28): repeat, lpad, rpad and array_fill, whose
  # output size a number sets. The planner folds an immutable call on constants and
  # EXPLAIN VERBOSE prints the result whole. Functions whose output is bounded by their
  # inputs stay (replace, regexp_replace and jsonb_pretty can grow it quadratically, and
  # || alone doubles a constant per nested subquery): the plan's size is bounded in SQL
  # by cupel_relations/4.
  @allowed [
    aggregates: ~w(count sum avg min max array_agg string_agg json_agg jsonb_agg json_agg_strict
         jsonb_agg_strict json_object_agg jsonb_object_agg json_object_agg_strict
         jsonb_object_agg_strict json_object_agg_unique jsonb_object_agg_unique
         json_object_agg_unique_strict jsonb_object_agg_unique_strict bool_and bool_or every
         bit_and bit_or bit_xor any_value stddev stddev_pop stddev_samp variance var_pop
         var_samp corr covar_pop covar_samp regr_avgx regr_avgy regr_count regr_intercept
         regr_r2 regr_slope regr_sxx regr_sxy regr_syy percentile_cont percentile_disc mode
         grouping),
    window: ~w(row_number rank dense_rank percent_rank cume_dist ntile lag lead first_value
         last_value nth_value),
    math: ~w(abs ceil ceiling floor round trunc sign sqrt cbrt exp ln log log10 power pow mod div
         width_bucket random pi degrees radians sin cos tan asin acos atan atan2 gcd lcm
         factorial scale min_scale trim_scale),
    string:
      ~w(length char_length character_length octet_length bit_length lower upper initcap left
         right substr substring position strpos replace translate btrim ltrim rtrim
         concat concat_ws split_part string_to_array array_to_string regexp_replace
         regexp_match regexp_matches regexp_split_to_array regexp_split_to_table regexp_like
         regexp_count regexp_substr regexp_instr starts_with reverse md5 sha224 sha256
         sha384 sha512 encode decode format quote_ident quote_literal quote_nullable to_hex
         ascii chr overlay normalize),
    json: ~w(to_json to_jsonb row_to_json array_to_json json_build_object jsonb_build_object
         json_build_array jsonb_build_array json_object jsonb_object json_array_length
         jsonb_array_length json_each jsonb_each json_each_text jsonb_each_text
         json_extract_path jsonb_extract_path json_extract_path_text jsonb_extract_path_text
         json_object_keys jsonb_object_keys json_array_elements jsonb_array_elements
         json_array_elements_text jsonb_array_elements_text json_typeof jsonb_typeof
         json_strip_nulls jsonb_strip_nulls jsonb_pretty jsonb_set jsonb_set_lax jsonb_insert
         jsonb_path_exists jsonb_path_match jsonb_path_query jsonb_path_query_array
         jsonb_path_query_first json_to_record jsonb_to_record json_to_recordset
         jsonb_to_recordset),
    date_time:
      ~w(now clock_timestamp statement_timestamp transaction_timestamp date_trunc date_part
         date_bin extract age make_date make_time make_timestamp make_timestamptz
         make_interval to_timestamp to_date to_char to_number justify_days justify_hours
         justify_interval isfinite timezone date_add date_subtract generate_series),
    arrays: ~w(array_length cardinality array_position array_positions array_append array_prepend
         array_cat array_remove array_replace array_dims array_lower array_upper array_ndims
         trim_array unnest generate_subscripts),
    casts:
      ~w(text int2 int4 int8 float4 float8 numeric bool date time timetz timestamp timestamptz
         interval varchar bpchar name uuid jsonb pg_typeof),
    comparison: ~w(num_nulls num_nonnulls),
    settings: ~w(current_setting)
  ]

  @allowed_names @allowed |> Keyword.values() |> List.flatten() |> MapSet.new()

  # Words that stand before a "(" in SQL, or in the expressions an EXPLAIN prints, without
  # calling a function: clauses, CASE, ANY, ROW, ARRAY, the SQL-standard forms (COALESCE,
  # EXTRACT, TRIM, JSON_OBJECT...) and type names with a modifier (numeric(10, 2),
  # character varying(3)).
  @keywords ~w(select from where and or not in exists any some all as on using join lateral
               values row array cast case when then else end filter over within group by
               order partition having union intersect except with recursive is distinct like
               ilike similar to between coalesce nullif greatest least trim collation for zone
               escape only rollup cube sets materialized varying character char varchar
               numeric decimal dec float bit time timestamp interval second current_time
               current_timestamp localtime localtimestamp limit offset fetch first next window
               rows range groups json json_object json_array json_arrayagg json_objectagg
               json_query json_value json_exists json_scalar json_serialize json_table columns)
            |> MapSet.new()

  @doc false
  # The functions query_sql allows, by group, for the guide and the story.
  @spec allowed() :: keyword([String.t()])
  def allowed, do: @allowed

  # `code` is {text, names} from mask/1: the text holds no quote, comment or string, and
  # each quoted identifier is a \0<n>\0 token naming elem(names, n).
  defp allowed_text(body) do
    case mask(body) do
      {:ok, text, names} -> allowed_code({text, names})
      {:refused, message} -> {:tool_error, message}
    end
  end

  defp allowed_code({text, _names} = code) do
    cond do
      # U&"..." is one token in PostgreSQL only when U& touches the quote.
      Regex.match?(~r/u&\x00/i, text) ->
        {:tool_error, ~s(query_sql does not allow U&"..." identifiers; write the name plainly.)}

      name = refused_call(code) ->
        {:tool_error, refused_function(name)}

      true ->
        {:ok, code}
    end
  end

  defp refused_call(code),
    do: Enum.find(calls(code), &(not MapSet.member?(@allowed_names, &1) and &1 not in @keywords))

  defp refused_function(name), do: "query_sql does not allow the function #{name}."

  # A quoted identifier's token, or an unquoted name. \0 is outside the unquoted class, so
  # a token always matches whole and never joins the name before or after it.
  @name ~S'(?:\x00(\d+)\x00|([A-Za-z_\x{80}-\x{10FFFF}][A-Za-z0-9_$\x{80}-\x{10FFFF}]*))'
  @identifier Regex.compile!(@name, "u")

  # Every identifier of the code: a quoted one as PostgreSQL reads it, an unquoted one
  # lower-cased, as Postgres folds it.
  defp identifiers({text, names}) do
    @identifier
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(&identifier(&1, names))
    |> Enum.uniq()
  end

  defp identifier([index], names), do: elem(names, String.to_integer(index))
  defp identifier(["", plain], _names), do: String.downcase(plain)

  # The names written before a "(": function calls, and also keywords and type names
  # (count, in, numeric). A name after AS, WITH or RECURSIVE is an alias's or a CTE's
  # column list (generate_series(1, 3) AS g(n)), not a call.
  @call Regex.compile!("(?:\\b(as|with|recursive)\\s+)?" <> @name <> "\\s*\\(", "iu")

  defp calls({text, names}) do
    @call
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.flat_map(fn
      ["" | name] -> [identifier(name, names)]
      [_alias | _name] -> []
    end)
    |> Enum.uniq()
  end

  # The names written after a ".": a schema's table, a table's column, or a function called
  # by attribute notation.
  @dotted Regex.compile!("\\.\\s*" <> @name, "u")

  defp dotted({text, names}) do
    @dotted
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(&identifier(&1, names))
    |> Enum.uniq()
  end

  # Runs of operator characters, as PostgreSQL's scanner reads them (op_chars).
  defp operators({text, _names}) do
    ~r{[+\-*/<>=~!@#%^&|`?]+}
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.uniq()
  end

  # Each row leaves PostgreSQL as its JSON text cut at this many characters, so a huge
  # value never reaches the BEAM (hardening #11 item 28: the LIMIT bounded rows, not bytes).
  @max_row_chars 8_192

  defp run(body, code, limit, config) do
    %{prefix: prefix, dashboard_query_timeout: ms} = config
    # #10: a login of its own, not SET LOCAL ROLE on :repo. A statement can undo a SET ROLE
    # from inside its own SELECT (set_config('role', 'none', true)) and then read as the
    # application's user; a session logged in as the restricted role has nothing to go back to.
    repo = config.query_sql_repo || config.repo
    # The newlines keep a trailing -- comment in `body` from swallowing the closing paren.
    subquery = "FROM (\n" <> body <> "\n) AS cupel_q"

    statements = %{
      rows:
        "SELECT left(to_json(cupel_q)::text, #{@max_row_chars}) #{subquery} " <>
          "LIMIT #{limit + 1}",
      columns: "SELECT * #{subquery} LIMIT 0"
    }

    result =
      Store.guard(fn ->
        repo.transaction(
          fn ->
            repo.query!("SET TRANSACTION READ ONLY", [], timeout: ms, log: false)
            repo.query!("SET LOCAL statement_timeout = #{ms}", [], timeout: ms, log: false)

            # mask/1 reads '...' as a standard string ('' doubles a quote, \ is plain);
            # with this off PostgreSQL would read \' as a quote and end strings elsewhere.
            repo.query!("SET LOCAL standard_conforming_strings = on", [],
              timeout: ms,
              log: false
            )

            # The catalog checks' recursive estimates are far off, and JIT compiling them
            # took 300 to 600 ms a call.
            repo.query!("SET LOCAL jit = off", [], timeout: ms, log: false)

            repo.query!(
              "SET LOCAL search_path TO #{Cupel.Migration.quote_ident(prefix)}",
              [],
              timeout: ms,
              log: false
            )

            repo.rollback(checked_select(repo, statements, code, config))
          end,
          timeout: ms + 2_000
        )
      end)

    case result do
      {:error, {:result, columns, rows}} -> {:ok, payload(columns, rows, limit)}
      {:error, {:postgres, message, _sqlstate}} -> {:tool_error, message}
      {:error, {:refused, message}} -> {:tool_error, message}
      error -> Tools.store_error(error, :no_range)
    end
  end

  # What makes a login more than a reader of Cupel's tables: it can become another role (a
  # superuser counts as a member of every role; a member switches with
  # set_config('role', ...)), it owns a relation, or it was granted a relation that is not
  # Cupel's, or a column of one. What PUBLIC may read is the database's own choice and is
  # not counted.
  @more_than_reader """
  SELECT EXISTS (
      SELECT 1 FROM pg_catalog.pg_roles r
      WHERE r.rolname <> session_user AND pg_catalog.pg_has_role(session_user, r.oid, 'MEMBER'))
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_roles me ON me.rolname = session_user
      LEFT JOIN LATERAL pg_catalog.aclexplode(c.relacl) a ON a.grantee = me.oid
      WHERE c.relowner = me.oid
         OR (a.grantee IS NOT NULL AND NOT (n.nspname = $1 AND left(c.relname, 6) = 'cupel_')))
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.pg_attribute t
      JOIN pg_catalog.pg_class c ON c.oid = t.attrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_roles me ON me.rolname = session_user
      CROSS JOIN LATERAL pg_catalog.aclexplode(t.attacl) a
      WHERE a.grantee = me.oid
        AND NOT (n.nspname = $1 AND left(c.relname, 6) = 'cupel_'))
  """

  # Such a login as :query_sql_repo would make the option look like a boundary and be none.
  defp restricted(_repo, nil, _prefix, _ms), do: :ok

  defp restricted(repo, _reader, prefix, ms) do
    case repo.query!(@more_than_reader, [prefix], timeout: ms, log: false).rows do
      [[false]] ->
        :ok

      _ ->
        {:refused,
         "query_sql is off: the login of query_sql_repo can do more than read Cupel's " <>
           "tables. It is a superuser, a member of another role, the owner of a table, or " <>
           "was granted a table that is not Cupel's. Give it a role of its own (README, MCP)."}
    end
  end

  # The columns come from the statement with LIMIT 0 (to_json's keys would lose a result
  # with no rows); the rows from the to_json wrapper, the one the plan check reads.
  defp checked_select(repo, statements, code, config) do
    %{prefix: prefix, dashboard_query_timeout: ms} = config

    with :ok <- restricted(repo, config.query_sql_repo, prefix, ms),
         :ok <- attribute_calls(repo, code, prefix, ms),
         :ok <- catalog_checks(repo, code, prefix, ms),
         :ok <- cupel_relations(repo, statements.rows, prefix, ms),
         {:rows, %{columns: columns}} <- select(repo, statements.columns, ms),
         {:rows, %{rows: rows}} <- select(repo, statements.rows, ms) do
      {:result, columns || [], rows}
    end
  end

  # Check 2, over the statement's text or a plan's expressions.
  defp catalog_checks(repo, code, prefix, ms) do
    with :ok <- built_in_functions(repo, calls(code), ms),
         :ok <- built_in_operators(repo, operators(code), prefix, ms) do
      built_in_types(repo, identifiers(code), ms)
    end
  end

  @foreign_functions """
  SELECT DISTINCT n.nspname, p.proname
  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE p.proname = ANY($1) AND n.nspname <> 'pg_catalog'
  ORDER BY 1, 2
  """

  defp built_in_functions(_repo, [], _ms), do: :ok

  defp built_in_functions(repo, calls, ms) do
    case repo.query!(@foreign_functions, [calls], timeout: ms, log: false).rows do
      [] ->
        :ok

      [[schema, name] | _] ->
        {:refused,
         "query_sql calls only PostgreSQL's built-in functions (pg_catalog); " <>
           "#{schema}.#{name} is not one."}
    end
  end

  # A name after a "." that is a function off the allow list, unless it is a column of one
  # of Cupel's tables (a column wins over attribute notation).
  @attribute_calls """
  SELECT p.proname
  FROM pg_catalog.pg_proc p
  WHERE p.proname = ANY($1)
    AND NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = $2 AND left(c.relname, 6) = 'cupel_' AND a.attnum > 0
        AND NOT a.attisdropped AND a.attname = p.proname)
  ORDER BY 1
  LIMIT 1
  """

  defp attribute_calls(repo, code, prefix, ms) do
    case Enum.reject(dotted(code), &MapSet.member?(@allowed_names, &1)) do
      [] ->
        :ok

      names ->
        case repo.query!(@attribute_calls, [names, prefix], timeout: ms, log: false).rows do
          [] -> :ok
          [[name]] -> {:refused, refused_function(name)}
        end
    end
  end

  # Only the prefix's operators are reachable: OPERATOR(schema.op) is refused by name.
  @foreign_operators """
  SELECT n.nspname, o.oprname
  FROM pg_catalog.pg_operator o JOIN pg_catalog.pg_namespace n ON n.oid = o.oprnamespace
  WHERE n.nspname = $2 AND n.nspname <> 'pg_catalog'
    AND EXISTS (SELECT 1 FROM unnest($1::text[]) AS r(run) WHERE strpos(r.run, o.oprname) > 0)
  ORDER BY 1, 2
  LIMIT 1
  """

  defp built_in_operators(_repo, [], _prefix, _ms), do: :ok

  defp built_in_operators(repo, runs, prefix, ms) do
    case repo.query!(@foreign_operators, [runs, prefix], timeout: ms, log: false).rows do
      [] ->
        :ok

      [[schema, name]] ->
        {:refused,
         "query_sql uses only PostgreSQL's built-in operators (pg_catalog); " <>
           "#{schema}.#{name} is not one."}
    end
  end

  # A type named in the text (by ::, CAST, a typed literal) runs its input function, its
  # casts and, for a domain, its checks, some at plan time. Refused when any of those, for
  # the type or a type it is built on (a domain's base, an array's element, a row's
  # columns), is a function outside pg_catalog.
  @foreign_types """
  WITH RECURSIVE named AS (
    SELECT t.oid, n.nspname, t.typname
    FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE t.typname = ANY($1) AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  ), parts AS (
    SELECT oid, nspname, typname FROM named
    UNION
    SELECT b.oid, parts.nspname, parts.typname
    FROM parts
    JOIN pg_catalog.pg_type x ON x.oid = parts.oid
    CROSS JOIN LATERAL (
      SELECT x.typbasetype UNION ALL SELECT x.typelem
      UNION ALL SELECT a.atttypid FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = x.typrelid AND a.attnum > 0
    ) AS b(oid)
    WHERE b.oid <> 0
  ), foreign_proc AS (
    SELECT p.oid
    FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname <> 'pg_catalog'
  )
  SELECT DISTINCT parts.nspname, parts.typname
  FROM parts
  WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                WHERE d.classid = 'pg_catalog.pg_type'::regclass AND d.objid = parts.oid
                  AND d.refclassid = 'pg_catalog.pg_proc'::regclass
                  AND d.refobjid IN (SELECT oid FROM foreign_proc))
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_constraint k
                JOIN pg_catalog.pg_depend d
                  ON d.classid = 'pg_catalog.pg_constraint'::regclass AND d.objid = k.oid
                WHERE k.contypid = parts.oid
                  AND d.refclassid = 'pg_catalog.pg_proc'::regclass
                  AND d.refobjid IN (SELECT oid FROM foreign_proc))
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_cast c
                WHERE parts.oid IN (c.castsource, c.casttarget)
                  AND c.castfunc IN (SELECT oid FROM foreign_proc))
  ORDER BY 1, 2
  LIMIT 1
  """

  defp built_in_types(_repo, [], _ms), do: :ok

  defp built_in_types(repo, names, ms) do
    case repo.query!(@foreign_types, [names], timeout: ms, log: false).rows do
      [] ->
        :ok

      [[schema, name]] ->
        {:refused,
         "query_sql uses only types whose functions are PostgreSQL's built-ins; " <>
           "#{schema}.#{name} is not one."}
    end
  end

  # Hardening #11 item 28, plan-time half: EXPLAIN VERBOSE prints a constant the planner
  # folds whole, and the statement's text does not bound it (|| through nested subqueries
  # doubles a constant per level). So the plan is read into a variable inside PostgreSQL
  # and handed back through a transaction-local setting only when it is at most
  # @max_plan_bytes; a bigger one comes back empty. The statement reaches the DO block as
  # that setting's value, never spliced into the block's text.
  @max_plan_bytes 262_144

  @bounded_explain """
  DO $cupel_explain$
  DECLARE plan text;
  BEGIN
    EXECUTE 'EXPLAIN (VERBOSE, FORMAT JSON) ' || current_setting('cupel.explain') INTO plan;
    IF octet_length(plan) > #{@max_plan_bytes} THEN
      plan := '';
    END IF;
    PERFORM set_config('cupel.explain', plan, true);
  END
  $cupel_explain$
  """

  defp cupel_relations(repo, wrapped, prefix, ms) do
    with {:rows, _} <- select(repo, "SELECT set_config('cupel.explain', $1, true)", [wrapped], ms),
         {:rows, _} <- planned(select(repo, @bounded_explain, [], ms), prefix),
         {:rows, %{rows: [[plan]]}} <-
           select(repo, "SELECT current_setting('cupel.explain')", [], ms) do
      checked_plan(repo, plan, prefix, ms)
    end
  end

  # Hardening #12 review 8 and 9: planning runs before check 3 and the plan checks, and it
  # evaluates expressions (an immutable call folded to a constant, a stable one estimated
  # for selectivity), so an error raised there can carry what a call read: a cast error
  # quoted a host table's XML back to the agent. Its text is kept only for errors parse
  # analysis raises (class 42: syntax, an unknown column or function; 0A: not supported),
  # which name what the statement wrote (a few, such as an unknown setting or a text cast to
  # regclass, quote the value of a call on the allow list instead); any other error is
  # reported by its SQLSTATE alone. Errors after all checks pass keep their text.
  #
  # 42501 is PostgreSQL refusing what the login may not read, before check 3 sees the plan
  # (with :query_sql_repo, any table that is not Cupel's), so it says the rule as well.
  defp planned({:postgres, message, "42501"}, prefix) do
    {:refused,
     "query_sql reads only Cupel's tables (cupel_*) in schema #{prefix}. " <>
       "PostgreSQL refused this statement: #{message}"}
  end

  defp planned({:postgres, _message, "42" <> _} = error, _prefix), do: error
  defp planned({:postgres, _message, "0A" <> _} = error, _prefix), do: error

  defp planned({:postgres, _message, sqlstate}, _prefix) do
    {:refused,
     "query_sql: PostgreSQL raised SQLSTATE #{sqlstate} while planning the statement. " <>
       "Planning evaluates expressions before the checks finish, so its message is withheld."}
  end

  defp planned(result, _prefix), do: result

  defp checked_plan(_repo, "", _prefix, _ms) do
    {:refused,
     "query_sql refuses a statement whose plan is over 262,144 bytes " <>
       "(a constant the planner folds is printed whole)."}
  end

  defp checked_plan(repo, plan, prefix, ms) do
    plan = plan_json(plan)

    with :ok <- plan_relations(plan, prefix) do
      plan_checks(repo, plan, prefix, ms)
    end
  end

  defp plan_relations(plan, prefix) do
    case Enum.find(relations(plan), &(not cupel_table?(&1, prefix))) do
      nil ->
        :ok

      {schema, name} ->
        {:refused,
         "query_sql reads only Cupel's tables (cupel_*) in schema #{prefix}; " <>
           "this statement reads #{schema}.#{name}."}
    end
  end

  # Checks 1 and 2 again, over the expressions PostgreSQL itself parsed (the plan's Output,
  # Filter, Function Call and the like). This catches calls the statement's text does not
  # show, such as one inside a view's definition. It is a second check, not the gate:
  # planning has already run any call the planner folds into a constant or evaluates to
  # estimate selectivity, so the text checks (and a lexer that ends quotes and comments
  # where PostgreSQL does) must stop a call first. The plan prints every call as name(...),
  # so attribute notation needs no check here.
  defp plan_checks(repo, plan, prefix, ms) do
    with {:ok, code} <- plan_code(plan_strings(plan)) do
      case refused_call(code) do
        nil -> catalog_checks(repo, code, prefix, ms)
        name -> {:refused, refused_function(name)}
      end
    end
  end

  # Each string is lexed on its own, so a quote one leaves open (a raw Alias holding ")
  # cannot run into the next; the names go into one tuple. The ; keeps one string's last
  # word from reading as a call on the next one's "(".
  defp plan_code(strings) do
    Enum.reduce_while(strings, {[], [], 0}, fn string, {texts, names, count} ->
      case lex(string, names, count) do
        {:ok, text, names, count} -> {:cont, {[text | texts], names, count}}
        refused -> {:halt, refused}
      end
    end)
    |> case do
      {:refused, _message} = refused ->
        refused

      {texts, names, _count} ->
        text = texts |> Enum.reverse() |> Enum.join("\n;\n")
        {:ok, {text, names |> Enum.reverse() |> List.to_tuple()}}
    end
  end

  defp plan_strings(text) when is_binary(text), do: [text]
  defp plan_strings(node) when is_map(node), do: node |> Map.values() |> plan_strings()
  defp plan_strings(list) when is_list(list), do: Enum.flat_map(list, &plan_strings/1)
  defp plan_strings(_value), do: []

  defp plan_json(plan) when is_binary(plan), do: Jason.decode!(plan)
  defp plan_json(plan), do: plan

  defp cupel_table?({schema, name}, prefix),
    do: schema == prefix and String.starts_with?(name, "cupel_")

  # Every {schema, relation} a plan scans, at any depth.
  defp relations(%{"Relation Name" => name} = node),
    do: [{Map.get(node, "Schema"), name} | node |> Map.values() |> Enum.flat_map(&relations/1)]

  defp relations(node) when is_map(node), do: node |> Map.values() |> Enum.flat_map(&relations/1)
  defp relations(list) when is_list(list), do: Enum.flat_map(list, &relations/1)
  defp relations(_value), do: []

  # A Postgres error in the statement (a write in a read-only transaction, an unknown
  # column) is the agent's to read, with its SQLSTATE for planned/1; a cancelled statement
  # or a lost connection is raised, so Store.guard/1 turns it into :timeout or :unavailable.
  defp select(repo, sql, params \\ [], ms) do
    case repo.query(sql, params, timeout: ms + 1_000, log: false) do
      {:ok, result} ->
        {:rows, result}

      {:error, %Postgrex.Error{postgres: %{code: code} = postgres} = error}
      when code != :query_canceled ->
        {:postgres, Exception.message(error), postgres.pg_code}

      {:error, error} ->
        raise error
    end
  end

  # A whole row decodes to its values in column order, duplicate names included; a cut one
  # is its JSON text with "…", in place of its values, counted in rows_cut.
  defp payload(columns, rows, limit) do
    {rows, truncated?} =
      if length(rows) > limit, do: {Enum.take(rows, limit), true}, else: {rows, false}

    rows = Enum.map(rows, fn [json] -> row(json) end)
    cut = Enum.count(rows, &match?({:cut, _}, &1))
    rows = Enum.map(rows, fn {_whole_or_cut, values} -> values end)

    %{columns: columns, rows: rows, row_count: length(rows)}
    |> then(&if(truncated?, do: Map.put(&1, :truncated, true), else: &1))
    |> then(&if(cut > 0, do: Map.put(&1, :rows_cut, cut), else: &1))
  end

  # Fractional numbers decode as Decimal, so value/1 returns them as exact strings.
  defp row(json) do
    case Jason.decode(json, floats: :decimals, objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{values: values}} ->
        {:whole, Enum.map(values, fn {_name, value} -> value(value) end)}

      _cut ->
        {:cut, [json <> "…"]}
    end
  end

  @doc false
  # A decoded JSON value as the tool returns it: an object as a map, and a number with a
  # fraction or an exponent (decoded as Decimal) as its exact decimal string.
  @spec value(term()) :: term()
  def value(%Decimal{} = decimal),
    do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  def value(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {name, value} -> {name, value(value)} end)

  def value(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, value(v)} end)
  def value(list) when is_list(list), do: Enum.map(list, &value/1)
  def value(other), do: other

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

  # A -- comment runs to the first \n or \r, as PostgreSQL's scanner reads it
  # (non_newline = [^\n\r]).
  defp skip_line(rest) do
    case :binary.match(rest, ["\n", "\r"]) do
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

  @nul "query_sql does not accept a NUL byte (\\0) in the SQL; PostgreSQL cannot read one."
  @unterminated ~s(query_sql cannot read a quoted identifier with no closing "; ) <>
                  "end it, or write the name plainly."

  @doc false
  # `sql` as code, for the name checks: every string literal, dollar-quoted body and comment
  # becomes one space, and every "quoted" identifier becomes the token \0<n>\0, where n is
  # its index in the names tuple (the name as PostgreSQL reads it, "" as one "). What is
  # left holds no quote character, so no later scan can open a quote where PostgreSQL does
  # not (hardening #12 review 8 and 9: a "(", "." or AS inside a quoted name misaligned the
  # call and attribute scans and hid calls between two identifiers). Uses the splitter's
  # rules for where strings and comments end (an unterminated one runs to the end of the
  # text). Refused, as it cannot be classified: a quoted identifier with no closing quote,
  # and a NUL byte, which no PostgreSQL text holds and which would forge a token.
  @spec mask(String.t()) :: {:ok, String.t(), tuple()} | {:refused, String.t()}
  def mask(sql) do
    with {:ok, text, names, _count} <- lex(sql, [], 0),
         do: {:ok, text, names |> Enum.reverse() |> List.to_tuple()}
  end

  # The names are kept reversed with their count, so the plan's strings share one tuple.
  defp lex(sql, names, count) do
    if String.contains?(sql, <<0>>),
      do: {:refused, @nul},
      else: mask(sql, nil, {[], names, count})
  end

  defp mask(<<>>, _prev, {acc, names, count}),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), names, count}

  defp mask(<<"--", rest::binary>>, _prev, state), do: masked(rest, skip_line(rest), state)

  defp mask(<<"/*", rest::binary>>, _prev, state),
    do: masked(rest, skip_block(rest, 1, 0), state)

  defp mask(<<e, "'", rest::binary>>, prev, {acc, names, count} = state) when e in [?E, ?e] do
    if identifier_char?(prev) or prev == ?.,
      do: masked(rest, skip_to(rest, "'"), {[e | acc], names, count}),
      else: masked(rest, skip_escaped(rest, 0), state)
  end

  defp mask(<<"'", rest::binary>>, _prev, state), do: masked(rest, skip_to(rest, "'"), state)

  defp mask(<<"\"", rest::binary>>, _prev, {acc, names, count}) do
    case skip_quoted(rest, 0) do
      nil ->
        {:refused, @unterminated}

      size ->
        <<quoted::binary-size(^size), ?", after_quote::binary>> = rest
        name = String.replace(quoted, ~s(""), ~s("))
        token = [0, Integer.to_string(count), 0]
        mask(after_quote, ?", {[token | acc], [name | names], count + 1})
    end
  end

  defp mask(<<"$", _::binary>> = rest, prev, {acc, names, count} = state) do
    case dollar_tag(rest, prev) do
      nil ->
        <<_, after_dollar::binary>> = rest
        mask(after_dollar, ?$, {[?$ | acc], names, count})

      tag ->
        size = byte_size(tag)
        <<_::binary-size(^size), body::binary>> = rest
        masked(body, skip_to(body, tag), state)
    end
  end

  defp mask(<<char, rest::binary>>, _prev, {acc, names, count}),
    do: mask(rest, char, {[char | acc], names, count})

  defp masked(_rest, nil, {acc, names, count}), do: mask(<<>>, nil, {[?\s | acc], names, count})

  defp masked(rest, skipped, {acc, names, count}) do
    <<_::binary-size(^skipped), after_skip::binary>> = rest
    mask(after_skip, nil, {[?\s | acc], names, count})
  end

  # Bytes of a quoted identifier's body before its closing quote ("" is an escaped quote,
  # as PostgreSQL's xddouble), or nil when it never closes.
  defp skip_quoted(<<>>, _count), do: nil
  defp skip_quoted(<<"\"\"", rest::binary>>, count), do: skip_quoted(rest, count + 2)
  defp skip_quoted(<<"\"", _::binary>>, count), do: count
  defp skip_quoted(<<_, rest::binary>>, count), do: skip_quoted(rest, count + 1)

  # $tag$ or $$ opens a dollar quote, unless the $ continues an identifier (foo$bar) or is
  # a parameter ($1). The tag follows PostgreSQL's scanner (dolq_start, dolq_cont), which
  # accepts bytes 0x80-0xFF, so the match is on bytes: $é$ is a tag.
  defp dollar_tag(rest, prev) do
    if identifier_char?(prev) do
      nil
    else
      case Regex.run(~r/\A\$(?:[A-Za-z_\x80-\xFF][A-Za-z0-9_\x80-\xFF]*)?\$/, rest) do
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
