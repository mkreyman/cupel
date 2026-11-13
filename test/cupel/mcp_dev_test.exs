defmodule Cupel.MCPDevTest do
  use Cupel.ConnCase, async: true

  alias Cupel.MCP.Result
  alias Cupel.MCP.Tools.Dev
  alias Cupel.Store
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
  # conn's peer is 127.0.0.1 and its host www.example.com.
  defp dev(conn, config \\ %{}), do: viewer_conn(%{conn | host: "localhost"}, %{}, config)

  defp sql(conn, sql, args \\ %{}, config \\ %{}),
    do: call_tool(dev(conn, config), "/dev-mcp", "query_sql", Map.put(args, "sql", sql))

  defp store!(spans, config \\ config()),
    do: assert({:ok, %{invalid: 0}} = Store.insert_all(spans, config: config))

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
      assert {:ok, ~U[2026-11-01 00:00:00.000000Z], 0} = DateTime.from_iso8601(started)
      assert Enum.at(rows, 1) |> Enum.at(1) == nil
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
    end

    test "search_path is the instance's prefix; an interval comes back inspected", %{conn: conn} do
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

      assert age =~ "Postgrex.Interval"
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
               sql(conn, "select pg_sleep(10)", %{}, %{dashboard_query_timeout: 50})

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
      assert Dev.mask("select $é$ ' $é$ , pg_read_file('x')") =~ "pg_read_file("
      # A -- comment ends at \r as well as \n.
      assert Dev.mask("select 1 -- c\r, pg_read_file('x')") =~ "pg_read_file("
    end

    test "a -- comment ended by \\r does not hide a denied call", %{conn: conn} do
      leak =
        "select 1 as x -- \r, query_to_xml('select usename from pg_catalog.pg_user', " <>
          "true, false, '') as leak \n"

      assert {true, "query_sql does not allow the function query_to_xml."} = sql(conn, leak)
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

      Repo.query!(
        "CREATE FUNCTION public.host_fn_#{schema}() RETURNS text LANGUAGE plpgsql " <>
          "AS $$ BEGIN RETURN 'secret'; END $$"
      )

      for sql <- [~s[select "#{schema}".host_secret()], "select host_fn_#{schema}()"] do
        assert {true, message} = sql(conn, sql), "expected a refusal: #{sql}"
        assert message =~ "query_sql calls only PostgreSQL's built-in functions"
      end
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

    test "the sql guide names every refused function" do
      guide = File.read!(Application.app_dir(:cupel, "priv/cupel/guides/sql.md"))
      {exact, prefixes} = Dev.denied()

      for name <- exact ++ prefixes do
        assert guide =~ "`#{name}`", "the sql guide does not name #{name}"
      end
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
    test "uuid bytes, other bytes and structs" do
      uuid =
        <<0xA0, 0xEE, 0xBC, 0x99, 0x9C, 0x0B, 0x4E, 0xF8, 0xBB, 0x6D, 0x6B, 0xB9, 0xBD, 0x38,
          0x0A, 0x11>>

      assert Dev.value(uuid) == "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"
      assert Dev.value(<<0xFF, 0xFE>>) == inspect(<<0xFF, 0xFE>>)
      assert Dev.value(%{"a" => [Decimal.new("1.50")]}) == %{"a" => ["1.5"]}
      assert Dev.value(~D[2026-11-12]) == "2026-11-12"
    end

    test "a text payload over the cap becomes the note" do
      assert Result.encode({:text, "short"}, nil, 100) == "short"
      assert %{"truncated" => true} = Jason.decode!(Result.encode({:text, "xxxxx"}, nil, 3))
    end
  end
end
