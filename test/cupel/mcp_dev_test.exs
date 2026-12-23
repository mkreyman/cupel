defmodule Cupel.MCPDevTest.MeasuringRepo do
  @moduledoc false
  # Cupel.Test.Repo, telling the calling process how many bytes each query's rows took in
  # the BEAM. Selected through config.repo.

  alias Cupel.Test.Repo

  @spec transaction((-> term()), keyword()) :: {:ok, term()} | {:error, term()}
  def transaction(fun, opts), do: Repo.transaction(fun, opts)
  @spec rollback(term()) :: no_return()
  def rollback(value), do: Repo.rollback(value)
  @spec query!(String.t(), list(), keyword()) :: Postgrex.Result.t()
  def query!(sql, params, opts), do: Repo.query!(sql, params, opts)

  @spec query(String.t(), list(), keyword()) :: {:ok, Postgrex.Result.t()} | {:error, term()}
  def query(sql, params, opts) do
    result = Repo.query(sql, params, opts)

    with {:ok, %{rows: rows}} when is_list(rows) <- result,
         do: send(self(), {:rows_bytes, :erlang.external_size(rows)})

    result
  end
end

defmodule Cupel.MCPDevTest do
  use Cupel.ConnCase, async: true

  alias Cupel.MCP.Result
  alias Cupel.MCP.Tools.Dev
  alias Cupel.Store
  alias Cupel.Test.ReaderRepo
  alias Cupel.Web.Load

  @allowed %{"can_view" => true, "scopes" => :all}
  @dev_only "query_sql and describe_tables exist only on a dev mount."

  defp rpc(conn, path, method, params) do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(message))
  end

  # {isError, decoded JSON or the raw text}
  defp call_tool(conn, path, name, args) do
    %{"result" => %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}} =
      conn
      |> rpc(path, "tools/call", %{"name" => name, "arguments" => args})
      |> json_response(200)

    case Jason.decode(text) do
      {:ok, decoded} -> {error?, decoded}
      {:error, _} -> {error?, text}
    end
  end

  defp names(conn, path) do
    %{"result" => %{"tools" => tools}} =
      conn |> rpc(path, "tools/list", %{}) |> json_response(200)

    Enum.map(tools, & &1["name"])
  end

  # The dev mount reads its config from the session too, and needs no viewer. allow_dev
  # admits only a loopback Host from a loopback peer (hardening #11 item 19); the test
  # conn's peer is 127.0.0.1 and its host www.example.com. query_sql needs
  # mcp_include_content on (hardening #11 item 29), so it is on unless a test says.
  defp dev(conn, config \\ %{}),
    do:
      viewer_conn(
        %{conn | host: "localhost"},
        %{},
        Map.merge(%{mcp_include_content: true}, config)
      )

  defp sql(conn, sql, args \\ %{}, config \\ %{}),
    do: call_tool(dev(conn, config), "/dev-mcp", "query_sql", Map.put(args, "sql", sql))

  defp store!(spans, config \\ config()),
    do: assert({:ok, %{invalid: 0}} = Store.insert_all(spans, config: config))

  defp largest_rows_bytes(largest) do
    receive do
      {:rows_bytes, bytes} -> largest_rows_bytes(max(bytes, largest))
    after
      0 -> largest
    end
  end

  defp count do
    %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM cupel_spans")
    n
  end

  # TC-1.21.1
  describe "which mount lists which tools" do
    test "a dev mount adds the SQL tools; a resolver mount refuses them", %{conn: conn} do
      dev_names = names(dev(conn), "/dev-mcp")
      assert "describe_tables" in dev_names
      assert "query_sql" in dev_names
      assert "load_guide" in dev_names

      mcp_names = names(viewer_conn(conn, @allowed), "/mcp")
      assert "load_guide" in mcp_names
      refute "describe_tables" in mcp_names
      refute "query_sql" in mcp_names

      for tool <- ["query_sql", "describe_tables"] do
        assert {true, @dev_only} =
                 call_tool(viewer_conn(conn, @allowed), "/mcp", tool, %{"sql" => "select 1"})
      end
    end

    test "load_guide serves the shipped guides; sql only on a dev mount", %{conn: conn} do
      mcp = viewer_conn(conn, @allowed)

      assert {false, "# Cupel traces" <> _} =
               call_tool(mcp, "/mcp", "load_guide", %{"topic" => "traces"})

      assert {false, "# Cupel evals" <> _} =
               call_tool(mcp, "/mcp", "load_guide", %{"topic" => "evals"})

      assert {true, message} = call_tool(mcp, "/mcp", "load_guide", %{"topic" => "sql"})
      assert message == "Invalid argument topic: must be one of traces, evals."

      assert {false, "# Cupel SQL" <> _} =
               call_tool(dev(conn), "/dev-mcp", "load_guide", %{"topic" => "sql"})

      assert {false, text} = call_tool(mcp, "/mcp", "load_guide", %{"topic" => "traces"})
      assert text == File.read!(Application.app_dir(:cupel, "priv/cupel/guides/traces.md"))
    end
  end

  # TC-1.21.2
  describe "describe_tables and query_sql over stored spans" do
    setup do
      spans =
        [spans: 25, kind: :llm, model: "gpt-4o"]
        |> trace()
        |> Enum.with_index()
        |> Enum.map(fn {span, i} ->
          started = DateTime.add(~U[2026-11-01 00:00:00.000000Z], i, :second)
          cost = if rem(i, 2) == 0, do: Decimal.new("0.0125")
          %{span | started_at: started, cost: cost}
        end)

      store!(spans)
      :ok
    end

    test "describe_tables lists cupel_spans with its columns and indexes", %{conn: conn} do
      assert {false, %{"prefix" => "public", "tables" => tables}} =
               call_tool(dev(conn), "/dev-mcp", "describe_tables", %{})

      # Version 2 (US-1.13) adds the four eval tables beside cupel_spans.
      assert Enum.map(tables, & &1["name"]) == [
               "cupel_datasets",
               "cupel_examples",
               "cupel_experiments",
               "cupel_results",
               "cupel_spans"
             ]

      assert %{"columns" => columns, "indexes" => indexes} =
               Enum.find(tables, &(&1["name"] == "cupel_spans"))

      assert %{"name" => "trace_id", "type" => "text", "nullable" => false} in columns
      assert %{"name" => "cost", "type" => "numeric", "nullable" => true} in columns

      definitions = Enum.map(indexes, & &1["definition"])
      assert Enum.any?(definitions, &(&1 =~ "UNIQUE INDEX" and &1 =~ "(trace_id, span_id)"))
      assert Enum.any?(definitions, &(&1 =~ "(scope, started_at)"))
    end

    test "a SELECT returns at most limit rows with JSON-safe values", %{conn: conn} do
      assert {false, result} =
               sql(
                 conn,
                 "select span_id, cost, started_at from cupel_spans order by started_at",
                 %{"limit" => 10}
               )

      assert %{"columns" => ["span_id", "cost", "started_at"], "rows" => rows} = result
      assert result["row_count"] == 10
      assert result["truncated"] == true
      assert length(rows) == 10

      [[_, cost, started] | _] = rows
      assert cost == "0.0125"
      assert {:ok, started, _offset} = DateTime.from_iso8601(started)
      assert DateTime.compare(started, ~U[2026-11-01 00:00:00Z]) == :eq
      assert Enum.at(rows, 1) |> Enum.at(1) == nil
    end

    # Hardening #11 item 28: the LIMIT bounded rows, not bytes, so a 2 MB value per row
    # reached the BEAM whole before the 4,000-character cut.
    # The value is built by an aggregate, which the planner never folds into the EXPLAIN.
    test "each row is cut in SQL, so a huge value never reaches the BEAM", %{conn: conn} do
      measuring = %{repo: Cupel.MCPDevTest.MeasuringRepo}

      sql =
        "select string_agg(left(s.span_id, 1), '') as big, 1 as n " <>
          "from cupel_spans s cross join generate_series(1, 100000) g " <>
          "group by s.span_id, s.started_at order by s.started_at limit 3"

      assert {false, %{"rows" => rows, "rows_cut" => 3, "row_count" => 3}} =
               sql(conn, sql, %{}, measuring)

      for [text] <- rows, do: assert(text =~ ~r/^{"big":"(.)\1{100}/)

      largest = largest_rows_bytes(0)
      assert largest < 3 * 8_192 * 2, "#{largest} bytes of rows reached the BEAM"

      # A row under the cut keeps its columns, in order, duplicates included.
      assert {false, %{"columns" => ["a", "a", "b"], "rows" => [[1, 2, %{"k" => [1, "x"]}]]}} =
               sql(conn, ~s(select 1 as a, 2 as a, '{"k": [1, "x"]}'::jsonb as b))

      refute Map.has_key?(elem(sql(conn, "select 1"), 1), "rows_cut")
    end

    # Hardening #11 item 28, plan-time half: a constant the planner folds is printed whole
    # in EXPLAIN VERBOSE. Size-expanding functions are refused by name (above); || through
    # nested subqueries doubles a constant per level with no function at all, so the plan
    # itself is bounded in PostgreSQL before it is sent.
    test "a plan over the bound is refused in SQL and never reaches the BEAM", %{conn: conn} do
      measuring = %{repo: Cupel.MCPDevTest.MeasuringRepo}

      doubling =
        Enum.reduce(1..19, "select 'x'::text as v0", fn level, inner ->
          "select v#{level - 1} || v#{level - 1} as v#{level} from (#{inner}) s#{level}"
        end)

      assert {true, message} = sql(conn, doubling, %{}, measuring)

      assert message ==
               "query_sql refuses a statement whose plan is over 262,144 bytes " <>
                 "(a constant the planner folds is printed whole)."

      largest = largest_rows_bytes(0)
      assert largest < 300_000, "#{largest} bytes of rows reached the BEAM"
    end

    # Review #6 finding 10: a JSON null is an absent argument (AC-1.21.5).
    test "a null limit takes its default; a null sql is missing", %{conn: conn} do
      assert {false, %{"rows" => [[1]], "row_count" => 1}} =
               sql(conn, "select 1", %{"limit" => nil})

      assert {true, "Missing argument sql."} =
               call_tool(dev(conn), "/dev-mcp", "query_sql", %{"sql" => nil})
    end

    test "a NUL byte in the SQL is a tool error naming it, not the database-down text",
         %{conn: conn} do
      assert {true, message} = sql(conn, "select 'a\u0000b'")
      refute message == Load.unavailable_message()
      assert {false, %{"rows" => [[1]]}} = sql(conn, "select 1")
    end

    test "a Postgres error is a tool error with its message", %{conn: conn} do
      assert {true, message} = sql(conn, "select nope from cupel_spans")
      assert message =~ ~s(column "nope" does not exist)

      # Raised while the rows are read, after every check passed: the text is kept.
      assert {true, message} = sql(conn, "select ('x' || span_id)::int from cupel_spans")
      assert message =~ "invalid input syntax for type integer"
    end

    # Hardening #12 review 8 and 9: planning evaluates expressions before check 3 and the
    # plan checks, so an error it raises is reported by SQLSTATE, without the values.
    test "an error raised while planning keeps its SQLSTATE and withholds its text",
         %{conn: conn} do
      for sql <- [
            "select 1 from cupel_spans " <>
              "where span_id = (current_setting('server_version')::int)::text",
            "select 'abc'::int"
          ] do
        assert {true, message} = sql(conn, sql), sql
        assert message =~ "SQLSTATE 22P02 while planning the statement", sql
        refute message =~ "invalid input syntax", sql
      end

      # Parse analysis evaluates nothing, so its 0A (not supported) text is kept, as 42's is.
      assert {true, message} = sql(conn, "select count(*) from cupel_spans for update")
      assert message =~ "FOR UPDATE is not allowed with aggregate functions"
    end

    test "search_path is the instance's prefix; an interval comes back as Postgres text",
         %{conn: conn} do
      prefix = "cupel_q_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE TABLE "#{prefix}".cupel_spans (LIKE public.cupel_spans INCLUDING ALL)]
      )

      store!(trace(spans: 1), config(prefix: prefix))

      assert {false, %{"row_count" => 1, "rows" => [[age]]}} =
               sql(conn, "select now() - started_at as age from cupel_spans", %{}, %{
                 prefix: prefix
               })

      assert age =~ ~r/^-?(\d+ days? )?\d{2}:\d{2}:\d{2}/
    end

    # Hardening #11 item 29: rows of cupel_spans are span content, which the other tools
    # leave out unless mcp_include_content is on.
    test "query_sql refuses, naming the setting, while mcp_include_content is off",
         %{conn: conn} do
      off = %{mcp_include_content: false, repo: Cupel.Test.FailingRepo}

      assert {true, message} = sql(conn, "select input from cupel_spans", %{}, off)
      assert message =~ "mcp_include_content"

      # describe_tables shows no content and stays available.
      assert {false, %{"tables" => [_ | _]}} =
               call_tool(
                 dev(conn, %{mcp_include_content: false}),
                 "/dev-mcp",
                 "describe_tables",
                 %{}
               )
    end

    # #10: the statement runs as the restricted role, whatever :repo logs in as.
    test "query_sql_repo runs the statement on its own login", %{conn: conn} do
      reader = %{query_sql_repo: ReaderRepo}
      role = ReaderRepo.role()

      # Never the content of a row: only that the session is the reader's.
      who = "select current_setting('session_authorization') as who, count(*) from cupel_spans"

      assert {false, %{"rows" => [[^role, _count]]}} = sql(conn, who, %{}, reader)
      assert {false, %{"rows" => [[other, _]]}} = sql(conn, who)
      refute other == role

      # The checks still run first, on both.
      assert {true, message} = sql(conn, "select set_config('role', 'x', true)", %{}, reader)
      assert message =~ "does not allow the function set_config"
    end

    test "the reader's login cannot read another table, nor change its role to one that can" do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               ReaderRepo.query("select * from public.schema_migrations", [])

      # The escape that SET LOCAL ROLE on :repo leaves open.
      escape = """
      select query_to_xml('select * from public.schema_migrations', false, true, '')::text
      from (select set_config('role', 'none', true) as r offset 0) s where s.r is not null
      """

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               ReaderRepo.query(escape, [])

      %{rows: [[main]]} = Repo.query!("select session_user::text")

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               ReaderRepo.query("select set_config('role', $1, true)", [main])
    end

    test "a host table is refused with the rule and PostgreSQL's reason", %{conn: conn} do
      reader = %{query_sql_repo: ReaderRepo}

      assert {true, message} = sql(conn, "select * from schema_migrations", %{}, reader)
      assert message =~ "query_sql reads only Cupel's tables (cupel_*) in schema public."
      assert message =~ "permission denied for table schema_migrations"
    end

    # Each login is made in the sandbox transaction, so none exists outside its test.
    for {label, statements} <- [
          {"a superuser", ["alter role LOGIN superuser"]},
          {"a member of a role, at any depth",
           [
             "create role LOGIN_top",
             "create role LOGIN_mid noinherit in role LOGIN_top",
             "grant LOGIN_mid to LOGIN"
           ]},
          {"the owner of a table",
           ["create table LOGIN_owned (id int)", "alter table LOGIN_owned owner to LOGIN"]},
          {"granted a table that is not Cupel's", ["grant select on schema_migrations to LOGIN"]},
          {"granted a column of a table that is not Cupel's",
           ["grant select (version) on schema_migrations to LOGIN"]}
        ] do
      test "a query_sql_repo login that is #{label} is refused", %{conn: conn} do
        login = "cupel_probe_#{System.unique_integer([:positive])}_#{System.pid()}"
        Repo.query!("create role #{login} noinherit")
        Repo.query!("grant select on cupel_spans to #{login}")

        for statement <- unquote(statements),
            do: Repo.query!(String.replace(statement, "LOGIN", login))

        Repo.query!("set local session authorization #{login}")

        assert {true, message} = sql(conn, "select 1 as one", %{}, %{query_sql_repo: Repo})
        assert message =~ "can do more than read Cupel's tables"
      end
    end

    test "a query_sql_repo login granted Cupel's tables alone is accepted", %{conn: conn} do
      login = "cupel_probe_#{System.unique_integer([:positive])}_#{System.pid()}"
      Repo.query!("create role #{login}")
      Repo.query!("grant select on cupel_spans to #{login}")
      Repo.query!("set local session authorization #{login}")

      assert {false, %{"rows" => [[_count]]}} =
               sql(conn, "select count(*) from cupel_spans", %{}, %{query_sql_repo: Repo})
    end

    test "a query_sql_repo that is down is the dashboard's text, and :repo is not used instead",
         %{conn: conn} do
      down = %{query_sql_repo: Cupel.Test.FailingRepo}

      assert {true, message} = sql(conn, "select 1 as one", %{}, down)
      assert message == Load.unavailable_message()
    end

    # A Postgres error can quote a value whole; a tool error is cut to the cap too.
    test "a tool error's text is cut to mcp_max_result_bytes", %{conn: conn} do
      assert {true, message} =
               sql(
                 conn,
                 "select ('x' || string_agg(left(s.span_id, 1), '')) ::int " <>
                   "from cupel_spans s cross join generate_series(1, 5000) g group by s.span_id",
                 %{},
                 %{
                   mcp_include_content: true,
                   mcp_max_result_bytes: 300
                 }
               )

      assert message =~ "invalid input syntax"
      assert byte_size(message) <= 300
      assert String.ends_with?(message, "…")
    end

    test "an unreachable database is the dashboard's text with HTTP 200", %{conn: conn} do
      assert {true, text} = sql(conn, "select 1", %{}, %{repo: Cupel.Test.FailingRepo})
      assert text == Load.unavailable_message()

      assert {true, ^text} =
               call_tool(
                 dev(conn, %{repo: Cupel.Test.FailingRepo}),
                 "/dev-mcp",
                 "describe_tables",
                 %{}
               )
    end
  end

  # TC-1.21.3
  describe "writes and second statements are refused" do
    setup do
      store!(trace(spans: 1))
      :ok
    end

    test "a write is a Postgres error and changes nothing", %{conn: conn} do
      before = count()

      assert {true, message} = sql(conn, "delete from cupel_spans")
      assert message =~ "syntax error"

      assert {true, message} =
               sql(conn, "with d as (delete from cupel_spans returning *) select * from d")

      assert message =~ "data-modifying statement"

      assert {true, message} = sql(conn, "select * from cupel_spans for update")
      assert message =~ "read-only transaction"

      assert count() == before
    end

    test "a second statement is refused before the database is touched", %{conn: conn} do
      # FailingRepo raises on any call, so the refusal proves no query ran.
      failing = %{repo: Cupel.Test.FailingRepo}

      assert {true, "Send one SQL statement at a time."} =
               sql(conn, "select 1; select 2", %{}, failing)

      assert {false, %{"rows" => [[";"]], "columns" => ["x"]}} = sql(conn, "select ';' as x;")
    end

    test "a slow statement is cancelled at dashboard_query_timeout", %{conn: conn} do
      assert {true, text} =
               sql(conn, "select count(*) from generate_series(1, 1000000000)", %{}, %{
                 dashboard_query_timeout: 50
               })

      assert text == Load.timeout_no_range_message()
    end
  end

  # G8: query_sql reads Cupel's tables only, not the host's tables, the catalogs, the
  # server's files or other databases.
  describe "what query_sql may read" do
    setup do
      store!(trace(spans: 1))
      :ok
    end

    test "a relation outside Cupel's tables is refused, naming it", %{conn: conn} do
      schema = "host_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{schema}"))
      Repo.query!(~s[CREATE TABLE "#{schema}".secrets (v text)])
      Repo.query!(~s[INSERT INTO "#{schema}".secrets VALUES ('patient Jane Doe')])
      # The default prefix is public, where a host keeps its own tables beside Cupel's.
      Repo.query!("CREATE TABLE public.host_patients_#{schema} (v text)")

      for {sql, relation} <- [
            {~s(select * from "#{schema}".secrets), "#{schema}.secrets"},
            {"select * from host_patients_#{schema}", "public.host_patients_#{schema}"},
            {"select * from pg_catalog.pg_class", "pg_catalog.pg_class"},
            {"select relname from pg_class", "pg_catalog.pg_class"},
            {"select * from information_schema.tables", "pg_catalog."},
            {"select * from pg_stat_activity", "pg_catalog."},
            {~s[select s.span_id from cupel_spans s join "#{schema}".secrets x on true],
             "#{schema}.secrets"}
          ] do
        assert {true, message} = sql(conn, sql), "expected a refusal: #{sql}"
        assert message =~ "query_sql reads only Cupel's tables (cupel_*) in schema public"
        assert message =~ relation, "#{sql}: #{message}"
      end
    end

    test "a non-public prefix refuses public, even Cupel's tables there", %{conn: conn} do
      prefix = "cupel_r_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE TABLE "#{prefix}".cupel_spans (LIKE public.cupel_spans INCLUDING ALL)]
      )

      assert {false, %{"rows" => [[0]]}} =
               sql(conn, "select count(*) from cupel_spans", %{}, %{prefix: prefix})

      assert {true, message} =
               sql(conn, "select count(*) from public.cupel_spans", %{}, %{prefix: prefix})

      assert message =~ "in schema #{prefix}"
      assert message =~ "public.cupel_spans"

      # search_path is the prefix alone (no public), so the unqualified name is the prefix's.
      assert {false, %{"rows" => [[path]]}} =
               sql(conn, "select current_setting('search_path')", %{}, %{prefix: prefix})

      refute path =~ "public"
    end

    test "functions that read files, large objects or other databases are refused first",
         %{conn: conn} do
      # FailingRepo raises on any call, so the refusal proves no query ran.
      failing = %{repo: Cupel.Test.FailingRepo}

      for {sql, function} <- [
            {"select pg_read_file('/etc/hostname')", "pg_read_file"},
            {"select pg_read_binary_file('/etc/hostname')", "pg_read_binary_file"},
            {"select * from pg_ls_dir('.')", "pg_ls_dir"},
            {"select pg_ls_waldir()", "pg_ls_waldir"},
            {"select pg_stat_file('/etc/hostname')", "pg_stat_file"},
            {"select PG_CATALOG.PG_READ_FILE('/etc/hostname')", "pg_read_file"},
            {~s[select "pg_read_file"('/etc/hostname')], "pg_read_file"},
            {"select pg_read_file /* c */ ('/etc/hostname')", "pg_read_file"},
            {"select lo_import('/etc/hostname')", "lo_import"},
            {"select lo_get(1)", "lo_get"},
            {"select dblink('dbname=x', 'select 1')", "dblink"},
            {"select query_to_xml('select 1', true, true, '')", "query_to_xml"},
            {"select table_to_xml('cupel_spans', true, true, '')", "table_to_xml"},
            {"select pg_stat_get_activity(null)", "pg_stat_get_activity"},
            {"select pg_stat_get_backend_activity(1)", "pg_stat_get_backend_activity"},
            {"select pg_stat_get_backend_pid(1)", "pg_stat_get_backend_pid"},
            {"select * from ts_stat('select 1')", "ts_stat"},
            {"select ts_rewrite('a'::tsquery, 'select 1')", "ts_rewrite"},
            {"select pg_terminate_backend(1)", "pg_terminate_backend"},
            {"select pg_cancel_backend(1)", "pg_cancel_backend"},
            {"select pg_reload_conf()", "pg_reload_conf"},
            {"select set_config('search_path', 'public', false)", "set_config"}
          ] do
        assert {true, message} = sql(conn, sql, %{}, failing), "expected a refusal: #{sql}"
        assert message == "query_sql does not allow the function #{function}.", sql
      end

      assert {true, message} = sql(conn, ~s[select U&"\\0070g_read_file"('x')], %{}, failing)
      assert message =~ ~s(U&"...")

      # ts_stat runs its SQL string itself, so the plan check never sees the inner relation:
      # against the real database it would return every word of pg_class's names.
      assert {true, "query_sql does not allow the function ts_stat."} =
               sql(
                 conn,
                 "select * from ts_stat('select to_tsvector(''simple'', relname::text) " <>
                   "from pg_catalog.pg_class')"
               )

      # Inside a string or a comment the name is text, not a call.
      assert {false, %{"rows" => [["pg_read_file('/etc/passwd')"]]}} =
               sql(conn, "select 'pg_read_file(''/etc/passwd'')' -- lo_import(1)")
    end

    # Hardening #11 items 26 and 27: a deny list leaks the next built-in. These run outside
    # the transaction (a session advisory lock, a replication slot, reset statistics) or
    # read the server's configuration, and none was on the deny list.
    test "a function outside the allow list is refused before any query", %{conn: conn} do
      failing = %{repo: Cupel.Test.FailingRepo}

      for {sql, function} <- [
            {"select pg_advisory_lock(42)", "pg_advisory_lock"},
            {"select pg_try_advisory_lock(42)", "pg_try_advisory_lock"},
            {"select pg_create_physical_replication_slot('cupel_x')",
             "pg_create_physical_replication_slot"},
            {"select pg_drop_replication_slot('cupel_x')", "pg_drop_replication_slot"},
            {"select pg_stat_reset()", "pg_stat_reset"},
            {"select * from pg_hba_file_rules()", "pg_hba_file_rules"},
            {"select * from pg_show_all_file_settings()", "pg_show_all_file_settings"},
            {"select pg_current_logfile()", "pg_current_logfile"},
            {"select pg_switch_wal()", "pg_switch_wal"},
            # Hardening #11 item 28: output sized by a number, folded whole into the plan.
            {"select repeat('x', 2000000)", "repeat"},
            {"select lpad('x', 2000000, 'y')", "lpad"},
            {"select rpad('x', 2000000)", "rpad"},
            {"select array_fill(1, array[2000000])", "array_fill"},
            {"select operator(pg_catalog.+)(1, 2)", "operator"}
          ] do
        assert {true, message} = sql(conn, sql, %{}, failing), "expected a refusal: #{sql}"
        assert message == "query_sql does not allow the function #{function}.", sql
      end
    end

    # Attribute notation calls a one-argument function without a "(" after its name:
    # (42::bigint).pg_advisory_lock takes the lock.
    test "a function called by attribute notation is refused", %{conn: conn} do
      for sql <- [
            "select (42::bigint).pg_advisory_lock",
            "select s.pg_advisory_lock from (select 42::bigint as k) s"
          ] do
        assert {true, "query_sql does not allow the function pg_advisory_lock."} =
                 sql(conn, sql),
               sql
      end

      assert %{rows: [[0]]} =
               Repo.query!(
                 "select count(*)::int from pg_locks " <>
                   "where locktype = 'advisory' and classid = 0 and objid = 42 and objsubid = 1"
               )

      # A column whose name is also a function's (name) is still a column.
      assert {false, %{"rows" => [[_]]}} = sql(conn, "select s.name from cupel_spans s")
    end

    # PostgreSQL allows bytes 0x80-0xFF in a dollar-quote tag. A lexer that did not saw
    # $é$ as code, took the ' inside it for a string, and so hid the query_to_xml call
    # from the name checks; the plan showed no relation, so all three checks passed and
    # the statement returned pg_catalog's rows (security review of PR #8).
    test "a non-ASCII dollar-quote tag does not hide a denied call", %{conn: conn} do
      leak =
        "SELECT $é$ ' $é$ AS a, query_to_xml('select usename from pg_catalog.pg_user', " <>
          "true, false, '') AS leak -- '"

      assert {true, "query_sql does not allow the function query_to_xml."} = sql(conn, leak)

      assert {false, %{"rows" => [["hello"]]}} = sql(conn, "select $é$hello$é$")
    end

    # The text checks are the gate: the planner runs immutable and stable calls before any
    # plan exists, so the lexer must end every quote and comment where PostgreSQL does.
    test "the lexer ends dollar quotes and -- comments where PostgreSQL does" do
      # $é$ is a tag (bytes 0x80-0xFF allowed), so the ' inside it is quoted text.
      assert {:ok, text, {}} = Dev.mask("select $é$ ' $é$ , pg_read_file('x')")
      assert text =~ "pg_read_file("
      # A -- comment ends at \r as well as \n.
      assert {:ok, text, {}} = Dev.mask("select 1 -- c\r, pg_read_file('x')")
      assert text =~ "pg_read_file("
    end

    test "the lexer turns each quoted identifier into a token, leaving no quote" do
      assert {:ok, "select \u00000\u0000(1), 1 as \u00001\u0000 from \u00002\u0000", names} =
               Dev.mask(~s[select "pg_sleep"(1), 1 as "a as (" from "q""uote"])

      assert names == {"pg_sleep", "a as (", ~s(q"uote)}

      assert {:refused, message} = Dev.mask(~s[select 1 as "open])
      assert message =~ "quoted identifier"
      assert {:refused, message} = Dev.mask("select 1 -- \u0000")
      assert message =~ "NUL"
    end

    test "a -- comment ended by \\r does not hide a denied call", %{conn: conn} do
      leak =
        "select 1 as x -- \r, query_to_xml('select usename from pg_catalog.pg_user', " <>
          "true, false, '') as leak \n"

      assert {true, "query_sql does not allow the function query_to_xml."} = sql(conn, leak)
    end

    # Hardening #12 review 8 and 9: the call and attribute regexes ran over text that still
    # held quoted identifiers, so a quote inside one ("a as ", "a.", "(t") let a match open
    # at an identifier's closing quote and swallow real code up to the next quote. A STABLE
    # off-list function in that span was folded during the bounded EXPLAIN and its result
    # came back in the cast error.
    test "a quoted identifier does not hide a call from the name checks", %{conn: conn} do
      n = System.unique_integer([:positive])
      Repo.query!("CREATE TABLE public.host_secret_#{n} (pw text)")
      Repo.query!("INSERT INTO public.host_secret_#{n} VALUES ('hunter2')")

      call =
        ~s[select * from (select 1 as "a as " from cupel_spans where span_id = ] <>
          ~s[(table_to_xml('public.host_secret_#{n}', true, false, '')::text::int)::text) as "(t"]

      assert {true, "query_sql does not allow the function table_to_xml."} = sql(conn, call)
    end

    test "a quoted identifier does not hide an attribute-notation call", %{conn: conn} do
      n = System.unique_integer([:positive])
      Repo.query!("CREATE VIEW public.host_view_#{n} AS SELECT 'hunter2'::text AS pw")

      # Text under 64 bytes between the quotes passed every check, and the view's definition
      # came back in the cast error.
      short =
        ~s[select 1 from cupel_spans "a." where span_id=(('public.host_view_#{n}'::text)] <>
          ~s[.pg_get_viewdef::int)::text and "a.".span_id is not null]

      assert {true, "query_sql does not allow the function pg_get_viewdef."} = sql(conn, short)

      # The finding's statement: the text between the quotes is over 63 bytes, which the
      # name lookup cannot encode, so before the fix it failed as "could not reach the
      # database" rather than leaking.
      attribute =
        ~s[select * from (select 1 as "a." from cupel_spans where span_id = ] <>
          ~s[(('public.host_view_#{n}'::regclass::oid).pg_get_viewdef::int)::text) as "t"]

      assert {true, "query_sql does not allow the function pg_get_viewdef."} =
               sql(conn, attribute)
    end

    test "quoted identifiers holding ( . AS WITH RECURSIVE and \"\" are names, not code",
         %{conn: conn} do
      failing = %{repo: Cupel.Test.FailingRepo}

      for {sql, function} <- [
            {~s[select 1 as "with (", pg_advisory_lock(42) as "x"], "pg_advisory_lock"},
            {~s[select 1 as "recursive ", pg_advisory_lock(42), 2 as "(y"], "pg_advisory_lock"},
            {~s[select 1 as "as", pg_advisory_lock(42) as "z("], "pg_advisory_lock"},
            {~s[select 1 as "q""as ", pg_advisory_lock(42) as """("], "pg_advisory_lock"},
            {~s[select "pg_advisory_lock"(42)], "pg_advisory_lock"},
            {~s[select pg_catalog."pg_advisory_lock" (42)], "pg_advisory_lock"},
            {~s[with "r(" as (select pg_advisory_lock(42)) select 1 as "("], "pg_advisory_lock"}
          ] do
        assert {true, message} = sql(conn, sql, %{}, failing), "expected a refusal: #{sql}"
        assert message == "query_sql does not allow the function #{function}.", sql
      end

      for sql <- [
            ~s[select 1 as "a.", (42::bigint).pg_advisory_lock as "b"],
            ~s[select (42::bigint)."pg_advisory_lock"],
            ~s[select (42::bigint) . "pg_advisory_lock" as "x."]
          ] do
        assert {true, "query_sql does not allow the function pg_advisory_lock."} =
                 sql(conn, sql),
               sql
      end

      assert {false, %{"columns" => columns, "rows" => [[1, 2, 3, 4, 1]]}} =
               sql(
                 conn,
                 ~s[select 1 as "a(b", 2 as "x.y", 3 as "as (", 4 as "q""uote", ] <>
                   ~s["count"(*)::int as "with recursive (" from cupel_spans]
               )

      assert columns == ["a(b", "x.y", "as (", ~s(q"uote), "with recursive ("]

      assert {false, %{"rows" => [[1]]}} =
               sql(conn, ~s[with recursive "r."("n.") as (select 1) select "n." from "r."])

      # U&"..." spells a name by escapes, so it stays refused before any query.
      assert {true, message} = sql(conn, ~s[select U&"\\0070g_sleep"(1)], %{}, failing)
      assert message =~ ~s(U&"...")

      # An unterminated quoted identifier cannot be classified, so it is refused unread.
      assert {true, message} = sql(conn, ~s[select 1 as "x, pg_advisory_lock(42)], %{}, failing)
      assert message =~ "quoted identifier"

      # The plan prints a relation's alias raw, so a lone " in one leaves a quote open in
      # the plan's text; that is refused too rather than read past.
      assert {true, message} = sql(conn, ~s[select 1 from cupel_spans as "a""b"])
      assert message =~ "quoted identifier"
    end

    test "strings are parsed with standard_conforming_strings on", %{conn: conn} do
      assert {false, %{"rows" => [["on"]]}} =
               sql(conn, "select current_setting('standard_conforming_strings')")
    end

    # A call the statement's text does not show (here inside a cupel_* view's definition)
    # is still checked: the plan's Output holds it as the server parsed it.
    test "a denied call found only in the plan is refused", %{conn: conn} do
      prefix = "cupel_v_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE VIEW "#{prefix}".cupel_leak AS ] <>
          ~s[SELECT query_to_xml('select usename from pg_catalog.pg_user', true, false, '') AS x]
      )

      assert {true, "query_sql does not allow the function query_to_xml."} =
               sql(conn, "select x::text from cupel_leak", %{}, %{prefix: prefix})
    end

    test "a function outside the built-in pg_catalog ones is refused", %{conn: conn} do
      schema = "host_fn_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{schema}"))

      Repo.query!(
        ~s[CREATE FUNCTION "#{schema}".host_secret() RETURNS text LANGUAGE plpgsql ] <>
          ~s[AS $$ BEGIN RETURN 'secret'; END $$]
      )

      for sql <- [~s[select "#{schema}".host_secret()], ~s[select "#{schema}".host_secret]] do
        assert {true, "query_sql does not allow the function host_secret."} = sql(conn, sql)
      end

      # A host function named like an allowed one (in the prefix, beside Cupel's tables)
      # would be the one an unqualified call finds for its argument types.
      prefix = "cupel_f_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE FUNCTION "#{prefix}".lower(int) RETURNS text LANGUAGE plpgsql ] <>
          ~s[AS $$ BEGIN RETURN 'secret'; END $$]
      )

      assert {true, message} = sql(conn, "select lower(1)", %{}, %{prefix: prefix})
      assert message =~ "query_sql calls only PostgreSQL's built-in functions"
      assert message =~ "#{prefix}.lower"
    end

    test "Cupel's tables with built-in functions, joins and CTEs are allowed", %{conn: conn} do
      assert {false, %{"rows" => [[1, 3]]}} =
               sql(
                 conn,
                 "with s as (select count(*)::int as n from cupel_spans s " <>
                   "left join cupel_datasets d on d.scope = s.scope) " <>
                   "select s.n, (select max(g) from generate_series(1, 3) g) from s"
               )

      assert {false, %{"rows" => [[_]]}} =
               sql(conn, "select coalesce(max(started_at), now()) from public.cupel_spans")
    end

    test "the sql guide names every allowed function" do
      guide = File.read!(Application.app_dir(:cupel, "priv/cupel/guides/sql.md"))

      for {_group, names} <- Dev.allowed(), name <- names do
        assert guide =~ "`#{name}`", "the sql guide does not name #{name}"
      end
    end

    # Hardening #11 item 30: an operator is a call the name checks never see, and the
    # planner runs it while folding constants. With a LANGUAGE sql function it is inlined
    # and leaves no trace in the plan.
    test "an operator outside pg_catalog is refused before it runs", %{conn: conn} do
      prefix = "cupel_o_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))
      Repo.query!(~s[CREATE TABLE "#{prefix}".ran (v text)])

      Repo.query!(
        ~s[CREATE FUNCTION "#{prefix}".probe(int, int) RETURNS boolean LANGUAGE plpgsql ] <>
          ~s[IMMUTABLE AS $$ BEGIN RAISE EXCEPTION 'host code ran'; END $$]
      )

      Repo.query!(
        ~s[CREATE OPERATOR "#{prefix}".=== ] <>
          ~s[(LEFTARG = int, RIGHTARG = int, FUNCTION = "#{prefix}".probe)]
      )

      assert {true, message} = sql(conn, "select 1 === 2 as x", %{}, %{prefix: prefix})
      assert message =~ "query_sql uses only PostgreSQL's built-in operators (pg_catalog)"
      assert message =~ "#{prefix}.==="

      # pg_catalog's operators still work there.
      assert {false, %{"rows" => [[true]]}} =
               sql(conn, "select 1 + 1 = 2 as x", %{}, %{prefix: prefix})
    end

    # A type's input function, cast or domain check is a call the name checks never see.
    test "a type whose functions are outside pg_catalog is refused", %{conn: conn} do
      prefix = "cupel_t_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE FUNCTION "#{prefix}".ok(text) RETURNS boolean LANGUAGE plpgsql ] <>
          ~s[IMMUTABLE AS $$ BEGIN RAISE EXCEPTION 'host code ran'; END $$]
      )

      Repo.query!(~s[CREATE DOMAIN "#{prefix}".checked AS text CHECK ("#{prefix}".ok(VALUE))])
      Repo.query!(~s[CREATE DOMAIN "#{prefix}".plain AS text])

      for sql <- ["select 'x'::checked", "select cast('x' as checked)", "select checked 'x'"] do
        assert {true, message} = sql(conn, sql, %{}, %{prefix: prefix}), sql
        assert message =~ "#{prefix}.checked is not one", sql
      end

      assert {false, %{"rows" => [["x"]]}} =
               sql(conn, "select 'x'::plain::text", %{}, %{prefix: prefix})
    end

    test "the guide's examples and common query shapes pass the checks", %{conn: conn} do
      guide = File.read!(Application.app_dir(:cupel, "priv/cupel/guides/sql.md"))
      examples = Regex.scan(~r/```sql\n(.*?)```/s, guide, capture: :all_but_first)
      assert length(examples) >= 3

      shapes = [
        "select kind, count(*) filter (where status = 'error') as errors, " <>
          "percentile_cont(0.95) within group (order by duration_us) as p95 " <>
          "from cupel_spans group by kind",
        "select name, row_number() over (partition by trace_id order by started_at) " <>
          "from cupel_spans",
        "select case when cost > 0 then 'paid' else 'free' end, extract(epoch from started_at), " <>
          "coalesce(model, 'none'), attributes ->> 'x', input #> '{a}', cast(cost as numeric(10, 2)) " <>
          "from cupel_spans where scope is distinct from 'x' and kind in ('llm', 'tool')",
        "select k, count(*) from cupel_spans s, jsonb_object_keys(s.attributes) as k group by k",
        "select exists (select 1 from cupel_spans), array(select span_id from cupel_spans), " <>
          "date_trunc('day', now() at time zone 'utc')::date, 'x'::varchar(3), now() - interval '1 day'"
      ]

      for sql <- Enum.map(examples, &hd/1) ++ shapes do
        assert {false, %{"rows" => _}} = sql(conn, sql), sql
      end
    end

    test "an alias's or a CTE's column list is not a call", %{conn: conn} do
      assert {false, %{"rows" => [[3]]}} =
               sql(conn, "select max(n) from generate_series(1, 3) as g(n)")

      assert {false, %{"rows" => [[1]]}} =
               sql(conn, "with recursive r(n) as (select 1) select n from r")
    end

    test "EXPLAIN and SHOW are refused: the statement runs as a subquery", %{conn: conn} do
      for sql <- ["explain select 1", "show search_path"] do
        assert {true, message} = sql(conn, sql)
        assert message =~ "syntax error"
      end
    end
  end

  describe "the statement splitter" do
    test "a ; inside quotes or comments is not a second statement" do
      for sql <- [
            "select ';'",
            "select 'it''s; fine'",
            ~S"select E'a\'; b'",
            ~s(select 1 as ";"),
            "select $$;$$",
            "select $tag$ ; $ $tag$",
            "select 1 -- ; select 2",
            "select 1 /* ; /* nested ; */ ; */",
            "select foo$bar from t"
          ] do
        assert {:ok, ^sql} = Dev.statement(sql), "expected one statement: #{sql}"
      end
    end

    test "one trailing ; and trailing comments are stripped or allowed" do
      assert {:ok, "select 1"} = Dev.statement("select 1;")
      assert {:ok, "select 1"} = Dev.statement("select 1; -- done\n  /* end */ ")
    end

    test "a second statement is found" do
      for sql <- ["select 1; select 2", "select ';'; delete from t", "select $1; select 2"] do
        assert :many = Dev.statement(sql), "expected two statements: #{sql}"
      end
    end

    # Review #6 finding 11: only a standalone e/E opens an escape string.
    test "an identifier ending in e before a quote is not an E'' string", %{conn: conn} do
      for sql <- [~S"select date'x\', ';' as y", ~S"select e'a\'b;c'", ~S"select x.e'a'"] do
        assert {:ok, ^sql} = Dev.statement(sql), "expected one statement: #{sql}"
      end

      for sql <- [~S"select date'2024\'; select 2 --'", ~S"select E'x'; select 2"] do
        assert :many = Dev.statement(sql), "expected two statements: #{sql}"
      end

      assert {false, %{"rows" => [["x\\", ";"]]}} =
               sql(conn, ~S"select text'x\' as x, ';' as y")

      assert {true, "Send one SQL statement at a time."} =
               sql(conn, ~S"select date'2024\'; select 2 --'")
    end

    test "an empty statement is a tool error", %{conn: conn} do
      assert {true, "Send one SQL statement; this one is empty."} = sql(conn, " ; ")
    end

    test "a trailing -- comment does not swallow the wrapper", %{conn: conn} do
      assert {false, %{"rows" => [[1]]}} = sql(conn, "select 1 as n -- the answer")
    end
  end

  describe "values" do
    test "a fraction is an exact string, at any depth" do
      assert Dev.value(%{"a" => [Decimal.new("1.50")]}) == %{"a" => ["1.5"]}
      assert Dev.value(Jason.OrderedObject.new([{"b", Decimal.new("0.10")}])) == %{"b" => "0.1"}
      assert Dev.value(7) == 7
    end

    test "uuid, bytea, interval and timestamp columns come back as Postgres text",
         %{conn: conn} do
      assert {false, %{"rows" => [[uuid, bytes, interval, at]]}} =
               sql(
                 conn,
                 "select 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid, '\\x0102'::bytea, " <>
                   "interval '1 day 2 hours', timestamptz '2026-11-12 10:00:00+00'"
               )

      assert uuid == "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"
      assert bytes == "\\x0102"
      assert interval == "1 day 02:00:00"
      assert {:ok, at, _} = DateTime.from_iso8601(at)
      assert DateTime.compare(at, ~U[2026-11-12 10:00:00Z]) == :eq
    end

    test "a text payload over the cap becomes the note" do
      assert Result.encode({:text, "short"}, nil, 100) == "short"
      assert %{"truncated" => true} = Jason.decode!(Result.encode({:text, "xxxxx"}, nil, 3))
    end
  end
end
