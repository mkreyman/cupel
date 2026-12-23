defmodule Cupel.MCPTest do
  use Cupel.ConnCase, async: true

  alias Cupel.MCP.Plug, as: MCPPlug
  alias Cupel.Store
  alias Cupel.Web.Load

  @allowed %{"can_view" => true, "scopes" => :all}

  defmodule RaisingRepo do
    @moduledoc false
    # Raises an error Cupel.Store does not translate, so it reaches the tool handler.
    @dialyzer :no_return
    @spec all(term(), keyword()) :: no_return()
    def all(_query, _opts \\ []), do: raise("boom from the repo")
    @spec one(term(), keyword()) :: no_return()
    def one(_query, _opts \\ []), do: raise("boom from the repo")
    @spec aggregate(term(), atom(), keyword()) :: no_return()
    def aggregate(_query, _aggregate, _opts \\ []), do: raise("boom from the repo")
    @spec query(String.t(), list(), keyword()) :: no_return()
    def query(_sql, _params \\ [], _opts \\ []), do: raise("boom from the repo")
  end

  defmodule UnencodableRepo do
    @moduledoc false
    # Returns one span whose input Jason cannot encode, so the handler succeeds and the
    # fault happens while the plug encodes its result.
    @spec all(term(), keyword()) :: [Cupel.Span.t()]
    def all(_query, _opts \\ []) do
      [
        %Cupel.Span{
          trace_id: "t1",
          span_id: "s1",
          scope: "acme",
          kind: :llm,
          name: "llm.chat",
          status: :ok,
          started_at: ~U[2026-11-01 00:00:00.000000Z],
          input: %{"pid" => {:not, :json}}
        }
      ]
    end

    # get_trace with span_id reads that one span (hardening #11 item 18).
    @spec one(term(), keyword()) :: Cupel.Span.t()
    def one(query, opts \\ []), do: query |> all(opts) |> hd()
  end

  defmodule DownUsageStore do
    @moduledoc false
    # A dashboard store whose usage/1 is down (G11).
    @spec usage(keyword()) :: {:error, :unavailable}
    def usage(_opts), do: {:error, :unavailable}
  end

  defp rpc(conn, method, params \\ nil, id \\ 1) do
    message =
      %{"jsonrpc" => "2.0", "method" => method}
      |> then(&if id, do: Map.put(&1, "id", id), else: &1)
      |> then(&if params, do: Map.put(&1, "params", params), else: &1)

    raw(conn, Jason.encode!(message))
  end

  defp raw(conn, body, path \\ "/mcp") do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, body)
  end

  # tools/call; returns {isError, the decoded text (or the raw text when not JSON)}.
  defp call_tool(conn, name, args) do
    %{"result" => %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}} =
      conn |> rpc("tools/call", %{"name" => name, "arguments" => args}) |> json_response(200)

    case Jason.decode(text) do
      {:ok, decoded} -> {error?, decoded}
      {:error, _} -> {error?, text}
    end
  end

  defp viewer(conn, viewer \\ @allowed, config \\ %{}), do: viewer_conn(conn, viewer, config)

  defp store!(spans),
    do: assert({:ok, %{invalid: 0}} = Store.insert_all(spans, config: config()))

  # A root and one llm child; `attrs` go on the child.
  defp llm_trace(root_attrs, child_attrs) do
    root = span(Map.merge(%{kind: :agent, name: "agent.run", duration_us: 1_500_000}, root_attrs))

    child =
      span(
        Map.merge(
          %{
            trace_id: root.trace_id,
            parent_span_id: root.span_id,
            kind: :llm,
            name: "llm.chat",
            started_at: root.started_at,
            duration_us: 1_000_000
          },
          child_attrs
        )
      )

    [root, child]
  end

  defp forward_calls(name) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:cupel, :mcp, :call],
      fn _, measurements, metadata, _ ->
        if metadata.name == name, do: send(test, {:mcp_call, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # TC-1.19.1
  describe "transport and protocol" do
    test "initialize, a notification, ping and tools/list", %{conn: conn} do
      conn = viewer(conn)

      resp = rpc(conn, "initialize", %{"protocolVersion" => "2025-06-18"}, 7)
      assert ["application/json" <> _] = get_resp_header(resp, "content-type")

      assert %{"jsonrpc" => "2.0", "id" => 7, "result" => result} = json_response(resp, 200)
      assert result["protocolVersion"] == "2025-06-18"
      assert result["serverInfo"] == %{"name" => "cupel", "version" => "0.1.0"}
      assert result["capabilities"] == %{"tools" => %{"listChanged" => false}}
      assert result["instructions"] =~ "Start with usage_summary"
      assert get_resp_header(resp, "mcp-session-id") == []

      resp = rpc(conn, "notifications/initialized", nil, nil)
      assert resp.status == 202
      assert resp.resp_body == ""

      assert %{"id" => 2, "result" => %{}} = conn |> rpc("ping", nil, 2) |> json_response(200)

      assert %{"result" => %{"tools" => tools}} = conn |> rpc("tools/list") |> json_response(200)

      assert Enum.map(tools, & &1["name"]) ==
               ["search_traces", "get_trace", "usage_summary"] ++
                 ~w(list_datasets add_span_to_dataset list_experiments experiment_summary) ++
                 ["compare_experiments", "load_guide"]

      for tool <- tools do
        assert is_binary(tool["description"])
        assert %{"type" => "object", "additionalProperties" => false} = tool["inputSchema"]
      end

      assert byte_size(Jason.encode!(tools)) < 6_000
    end

    test "GET answers 405", %{conn: conn} do
      resp = conn |> viewer() |> get("/mcp")
      assert resp.status == 405
      assert get_resp_header(resp, "allow") == ["POST"]
    end

    test "an unknown method, a body that is not JSON, and a batch", %{conn: conn} do
      conn = viewer(conn)

      assert %{"id" => 1, "error" => %{"code" => -32_601}} =
               conn |> rpc("nope") |> json_response(200)

      assert %{"id" => nil, "error" => %{"code" => -32_700}} =
               conn |> raw("{not json") |> json_response(200)

      assert %{"error" => %{"code" => -32_600}} =
               conn
               |> raw(Jason.encode!([%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}]))
               |> json_response(200)
    end

    test "a body the host's pipeline already parsed is used as is", %{conn: conn} do
      # allow_dev admits only a loopback Host from a loopback peer (hardening #11 item 19).
      conn = %{conn | host: "localhost"}
      unstarted = Cupel.Router.__mcp_options__([allow_dev: true], :dev, "/mcp")

      not_started =
        conn
        |> Map.put(:body_params, %{"jsonrpc" => "2.0", "id" => 3, "method" => "ping"})
        |> Map.put(:method, "POST")
        |> MCPPlug.call(unstarted)

      # The default :config reads the instance started as Cupel, which no test starts.
      assert not_started.status == 503
      assert %{"error" => %{"code" => -32_001}} = Jason.decode!(not_started.resp_body)

      access =
        Cupel.Router.__mcp_options__(
          [allow_dev: true, config: {Cupel.Test.DashboardConfig, :build, []}],
          :dev,
          "/mcp"
        )

      parsed =
        conn
        |> Map.put(:body_params, %{"jsonrpc" => "2.0", "id" => 3, "method" => "ping"})
        |> Map.put(:method, "POST")
        |> MCPPlug.call(access)

      assert %{"id" => 3, "result" => %{}} = Jason.decode!(parsed.resp_body)

      batch =
        conn
        |> Map.put(:body_params, %{"_json" => [%{"jsonrpc" => "2.0", "id" => 1}]})
        |> Map.put(:method, "POST")
        |> MCPPlug.call(access)

      assert %{"error" => %{"code" => -32_600}} = Jason.decode!(batch.resp_body)
    end

    test "cupel_mcp refuses an unknown option, naming it" do
      assert_raise ArgumentError, ~r/unknown cupel_mcp option :as/, fn ->
        Cupel.Router.__mcp_options__([as: :x], :test, "/mcp")
      end

      assert_raise ArgumentError, ~r/:allow_dev must be a boolean/, fn ->
        Cupel.Router.__mcp_options__([allow_dev: "yes"], :test, "/mcp")
      end
    end

    test "an unknown tool is a tool error", %{conn: conn} do
      assert {true, "Unknown tool nope."} = conn |> viewer() |> call_tool("nope", %{})
    end
  end

  # TC-1.19.2
  describe "refusal and scope isolation" do
    setup do
      [acme_root | _] = acme = llm_trace(%{scope: "acme", name: "acme.run"}, %{model: "m"})

      [globex_root | _] =
        globex = llm_trace(%{scope: "globex", name: "globex.run"}, %{model: "m"})

      store!(acme ++ globex)
      %{acme: acme_root.trace_id, globex: globex_root.trace_id}
    end

    test "a refusing resolver and a mount without one answer 403 and -32001", %{
      conn: conn,
      globex: globex
    } do
      refused = viewer(conn, %{"can_view" => false})

      for {method, params} <- [
            {"tools/call", %{"name" => "search_traces", "arguments" => %{}}},
            {"tools/call", %{"name" => "get_trace", "arguments" => %{"trace_id" => globex}}},
            {"tools/list", nil}
          ] do
        assert %{"error" => %{"code" => -32_001, "message" => message}} =
                 refused |> rpc(method, params) |> json_response(403)

        assert message ==
                 "You do not have access to Cupel. Ask whoever runs this app to grant it."
      end

      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer()
               |> raw(
                 Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}),
                 "/mcp-locked"
               )
               |> json_response(403)
    end

    test "a raising resolver is refused and reported", %{conn: conn} do
      name = unique_name()
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :resolver, :error],
        fn _, _, metadata, _ ->
          if metadata.name == name, do: send(test, {:resolver_error, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer(%{"raise" => true}, %{name: name})
               |> rpc("tools/call", %{"name" => "search_traces", "arguments" => %{}})
               |> json_response(403)

      assert_receive {:resolver_error, %{callback: :user, resolver: Cupel.Test.Resolver}}
      refute_received {:resolver_error, _}
    end

    test "bad scopes from the resolver are refused", %{conn: conn} do
      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer(%{"can_view" => true, "scopes" => [:not_a_string]})
               |> rpc("tools/list")
               |> json_response(403)
    end

    test "a viewer with scopes [\"acme\"] never sees globex", %{conn: conn} = ctx do
      conn = viewer(conn, %{"can_view" => true, "scopes" => ["acme"]})

      assert {false, %{"traces" => [trace], "total" => 1}} = call_tool(conn, "search_traces", %{})
      assert trace["trace_id"] == ctx.acme

      assert {true, "No trace with that id is visible to you."} =
               call_tool(conn, "get_trace", %{"trace_id" => ctx.globex})

      assert {false, %{"rows" => [%{"calls" => 1}]}} =
               call_tool(conn, "usage_summary", %{"group_by" => "scope"})
    end
  end

  # TC-1.19.3
  describe "search_traces and usage_summary over seeded spans" do
    setup do
      now = DateTime.utc_now()

      traces =
        for i <- 1..30 do
          model = if rem(i, 2) == 0, do: "claude-haiku", else: "claude-sonnet"
          cost = if model == "claude-haiku", do: Decimal.new("0.01"), else: Decimal.new("0.05")

          llm_trace(
            %{scope: "acme", name: "run-#{i}", started_at: DateTime.add(now, -i * 2, :hour)},
            %{
              model: model,
              input_tokens: 100 + i,
              output_tokens: 10 + i,
              cache_read_tokens: 1_000,
              attributes: %{
                "gen_ai.operation.name" => if(rem(i, 3) == 0, do: "summary", else: "chat"),
                "request_id" => "r-#{i}"
              },
              cost: cost,
              duration_us: i * 10_000,
              status: if(i <= 4, do: :error, else: :ok),
              error: if(i <= 4, do: "boom")
            }
          )
        end

      store!(List.flatten(traces))
      %{children: Enum.map(traces, &List.last/1)}
    end

    test "pages, totals and filters", %{conn: conn} do
      conn = viewer(conn)

      assert {false, %{"traces" => page1, "total" => 30}} =
               call_tool(conn, "search_traces", %{"since" => "7d", "limit" => 20})

      assert length(page1) == 20

      assert {false, %{"traces" => page2, "total" => 30}} =
               call_tool(conn, "search_traces", %{"since" => "7d", "limit" => 20, "offset" => 20})

      assert length(page2) == 10

      assert MapSet.disjoint?(
               MapSet.new(page1, & &1["trace_id"]),
               MapSet.new(page2, & &1["trace_id"])
             )

      [newest | _] = page1
      assert newest["name"] == "run-1"
      assert newest["models"] == ["claude-sonnet"]
      assert newest["status"] == "error"
      assert newest["total_tokens"] == 101 + 11 + 1_000
      assert newest["cost"] == "0.05"
      assert newest["latency_ms"] == 1500.0
      assert {:ok, _, 0} = DateTime.from_iso8601(newest["started_at"])

      # i in 1..4 errored; the odd ones (1, 3) used claude-sonnet.
      assert {false, %{"traces" => errored, "total" => 2}} =
               call_tool(conn, "search_traces", %{
                 "since" => "7d",
                 "model" => "claude-sonnet",
                 "status" => "error"
               })

      assert Enum.map(errored, & &1["name"]) == ["run-1", "run-3"]

      # run-1..run-11 are 2..22 h old; run-12, at 24 h when seeded, is older by call time.
      assert {false, %{"total" => 11}} = call_tool(conn, "search_traces", %{"since" => "24h"})

      assert {false, %{"total" => 1, "traces" => [%{"name" => "run-12"}]}} =
               call_tool(conn, "search_traces", %{"since" => "7d", "name_contains" => "N-12"})
    end

    test "usage by model and by scope matches the fixtures", %{conn: conn, children: children} do
      conn = viewer(conn)

      assert {false, %{"group_by" => "model", "rows" => rows}} =
               call_tool(conn, "usage_summary", %{"since" => "7d"})

      expected =
        children
        |> Enum.group_by(& &1.model)
        |> Enum.map(fn {model, spans} ->
          durations = spans |> Enum.map(& &1.duration_us) |> Enum.sort()

          %{
            "group" => model,
            "calls" => length(spans),
            "errors" => Enum.count(spans, &(&1.status == :error)),
            "input_tokens" => spans |> Enum.map(& &1.input_tokens) |> Enum.sum(),
            "output_tokens" => spans |> Enum.map(& &1.output_tokens) |> Enum.sum(),
            "cache_read_tokens" => spans |> Enum.map(& &1.cache_read_tokens) |> Enum.sum(),
            "cache_write_tokens" => 0,
            "unpriced_calls" => 0,
            "cost" =>
              spans
              |> Enum.map(& &1.cost)
              |> Enum.reduce(&Decimal.add/2)
              |> Decimal.to_string(:normal),
            "p95_ms" => Float.round(percentile(durations, 0.95) / 1000, 1)
          }
        end)

      # claude-sonnet's total cost is higher, so it comes first.
      assert [%{"group" => "claude-sonnet"}, %{"group" => "claude-haiku"}] = rows
      assert Enum.sort_by(rows, & &1["group"]) == Enum.sort_by(expected, & &1["group"])

      assert {false, %{"rows" => [%{"group" => "acme", "calls" => 30, "errors" => 4}]}} =
               call_tool(conn, "usage_summary", %{"since" => "7d", "group_by" => "scope"})

      assert {false, %{"rows" => by_name}} =
               call_tool(conn, "usage_summary", %{"since" => "7d", "group_by" => "name"})

      assert [%{"group" => "llm.chat", "calls" => 30}] = by_name
    end

    # #17 item 2
    test "usage by an attribute the redactors leave readable", %{conn: conn} do
      conn = viewer(conn)
      args = %{"since" => "7d", "group_by" => "attribute:gen_ai.operation.name"}

      assert {false, %{"group_by" => "attribute:gen_ai.operation.name", "rows" => rows}} =
               call_tool(conn, "usage_summary", args)

      assert rows |> Enum.map(&{&1["group"], &1["calls"]}) |> Enum.sort() ==
               [{"chat", 20}, {"summary", 10}]

      # No span carries it: one group without a label.
      assert {false, %{"rows" => [%{"group" => nil, "calls" => 30}]}} =
               call_tool(conn, "usage_summary", %{
                 "since" => "7d",
                 "group_by" => "attribute:stop_reason"
               })
    end

    test "usage refuses an attribute that can be hashed or names one call", %{conn: conn} do
      for key <- [
            "customer_name",
            "error.type",
            "request_id",
            "gen_ai.usage.input_tokens",
            "x' OR 1=1 --"
          ] do
        assert {true, "Invalid argument group_by: must be one of " <> _} =
                 conn
                 |> viewer()
                 |> call_tool("usage_summary", %{"group_by" => "attribute:" <> key})
      end
    end
  end

  # percentile_cont: linear interpolation between the two nearest ranks.
  defp percentile(sorted, p) do
    rank = p * (length(sorted) - 1)
    lo = floor(rank)
    hi = ceil(rank)
    a = Enum.at(sorted, lo)
    b = Enum.at(sorted, hi)
    a + (b - a) * (rank - lo)
  end

  # TC-1.19.4
  describe "get_trace" do
    setup do
      [root | _] =
        spans =
        llm_trace(%{scope: "acme"}, %{
          model: "m1",
          input: %{"prompt" => "hello"},
          output: "world",
          attributes: %{"k" => "v"}
        })

      second =
        span(%{
          trace_id: root.trace_id,
          parent_span_id: root.span_id,
          kind: :llm,
          model: "m2",
          input: "q",
          output: "a",
          started_at: DateTime.add(root.started_at, 1, :second)
        })

      store!(spans ++ [second])
      %{root: root, llm: Enum.at(spans, 1)}
    end

    test "spans without content, then one span without and with content", %{conn: conn} = ctx do
      assert {false, %{"spans" => spans, "truncated" => false}} =
               conn |> viewer() |> call_tool("get_trace", %{"trace_id" => ctx.root.trace_id})

      assert length(spans) == 3
      assert hd(spans)["span_id"] == ctx.root.span_id
      refute Enum.any?(spans, &Map.has_key?(&1, "input"))

      assert Map.keys(hd(spans)) |> Enum.sort() ==
               ~w(cache_read_tokens cache_write_tokens cost duration_ms error input_tokens kind model name output_tokens parent_span_id span_id status)

      args = %{"trace_id" => ctx.root.trace_id, "span_id" => ctx.llm.span_id}

      assert {false, %{"span" => omitted}} = conn |> viewer() |> call_tool("get_trace", args)
      omitted_text = "omitted: mcp_include_content is false"

      assert {omitted["input"], omitted["output"], omitted["attributes"]} ==
               {omitted_text, omitted_text, omitted_text}

      assert {false, %{"span" => full}} =
               conn
               |> viewer(@allowed, %{mcp_include_content: true})
               |> call_tool("get_trace", args)

      assert full["input"] == %{"prompt" => "hello"}
      assert full["output"] == "world"
      assert full["attributes"] == %{"k" => "v"}
      assert full["model"] == "m1"
    end

    # Area review: a span's error text can quote the content (and HashContent leaves it in
    # clear), so without mcp_include_content it is the omitted marker; nil stays nil.
    test "span error text is omitted without content", %{conn: conn, root: root} do
      failed =
        span(%{
          trace_id: root.trace_id,
          parent_span_id: root.span_id,
          kind: :llm,
          status: :error,
          error: "bad request: patient Jane Doe",
          started_at: DateTime.add(root.started_at, 2, :second)
        })

      store!([failed])
      omitted_text = "omitted: mcp_include_content is false"
      trace = %{"trace_id" => root.trace_id}
      one = Map.put(trace, "span_id", failed.span_id)

      assert {false, %{"spans" => spans}} = conn |> viewer() |> call_tool("get_trace", trace)
      by_id = Map.new(spans, &{&1["span_id"], &1})
      assert by_id[failed.span_id]["error"] == omitted_text
      assert by_id[root.span_id]["error"] == nil

      assert {false, %{"span" => span}} = build_conn() |> viewer() |> call_tool("get_trace", one)
      assert span["error"] == omitted_text

      content = viewer(build_conn(), @allowed, %{mcp_include_content: true})
      assert {false, %{"spans" => spans}} = call_tool(content, "get_trace", trace)
      assert Enum.find(spans, &(&1["span_id"] == failed.span_id))["error"] =~ "Jane Doe"
      assert {false, %{"span" => span}} = call_tool(content, "get_trace", one)
      assert span["error"] =~ "Jane Doe"
    end

    test "an unknown trace or span is the not-visible tool error", %{conn: conn} = ctx do
      conn = viewer(conn)
      text = "No trace with that id is visible to you."
      assert {true, ^text} = call_tool(conn, "get_trace", %{"trace_id" => "0000"})

      assert {true, ^text} =
               call_tool(conn, "get_trace", %{
                 "trace_id" => ctx.root.trace_id,
                 "span_id" => "nope"
               })
    end

    # Review #6 finding 5: text Postgres would refuse is not found, not a database error.
    test "a NUL byte in a trace id or a search filter finds nothing", %{conn: conn} = ctx do
      conn = viewer(conn)
      text = "No trace with that id is visible to you."
      assert {true, ^text} = call_tool(conn, "get_trace", %{"trace_id" => "\u0000"})

      assert {true, ^text} =
               call_tool(conn, "get_trace", %{"trace_id" => ctx.root.trace_id <> "\u0000"})

      for {arg, value} <- [
            {"model", "m1\u0000"},
            {"name_contains", "\u0000"},
            {"scope", "acme\u0000"}
          ] do
        assert {false, %{"traces" => [], "total" => 0}} =
                 call_tool(conn, "search_traces", %{"since" => "7d", arg => value})
      end
    end
  end

  # TC-1.19.5
  describe "size cap, string cut, bad arguments and store errors" do
    test "a list over the cap is cut to the rows that fit", %{conn: conn} do
      store!(Enum.flat_map(1..50, fn i -> llm_trace(%{name: "run-#{i}"}, %{model: "m"}) end))

      %{"result" => %{"content" => [%{"text" => text}]}} =
        conn
        |> viewer(@allowed, %{mcp_max_result_bytes: 2_000})
        |> rpc("tools/call", %{"name" => "search_traces", "arguments" => %{"limit" => 50}})
        |> json_response(200)

      assert byte_size(text) <= 2_000
      assert %{"truncated" => true, "traces" => traces, "total" => 50} = Jason.decode!(text)
      assert traces != [] and length(traces) < 50
    end

    test "a long string is cut to 4,000 characters", %{conn: conn} do
      [root, child] = llm_trace(%{}, %{output: String.duplicate("é", 10_000)})
      store!([root, child])

      assert {false, %{"span" => %{"output" => output}}} =
               conn
               |> viewer(@allowed, %{mcp_include_content: true})
               |> call_tool("get_trace", %{
                 "trace_id" => root.trace_id,
                 "span_id" => child.span_id
               })

      assert String.length(output) == 4_001
      assert String.ends_with?(output, "é…")
    end

    test "a bad argument names it", %{conn: conn} do
      conn = viewer(conn)

      assert {true, "Invalid argument limit: must be an integer from 1 to 50."} =
               call_tool(conn, "search_traces", %{"limit" => 500})

      assert {true, "Invalid argument since: must be one of 1h, 24h, 30d, 7d."} =
               call_tool(conn, "search_traces", %{"since" => "1y"})

      assert {true, "Unknown argument sql."} = call_tool(conn, "search_traces", %{"sql" => "x"})
      assert {true, "Missing argument trace_id."} = call_tool(conn, "get_trace", %{})
    end

    # Review #6 finding 10: a JSON null is an absent argument (AC-1.19.7).
    test "a null argument takes its default, never an HTTP 500", %{conn: conn} do
      conn = viewer(conn)

      assert {false, %{"traces" => [], "total" => 0}} =
               call_tool(conn, "search_traces", %{"since" => nil, "limit" => nil})

      assert {false, %{"group_by" => "model", "rows" => []}} =
               call_tool(conn, "usage_summary", %{"group_by" => nil, "since" => nil})

      assert {true, "Missing argument trace_id."} =
               call_tool(conn, "get_trace", %{"trace_id" => nil})

      assert {true, "Missing argument topic."} = call_tool(conn, "load_guide", %{"topic" => nil})
    end

    # Review #6 finding 10: a handler that raises is a tool error and an internal_error event.
    test "a raising handler is a generic tool error, never an HTTP 500", %{conn: conn} do
      name = unique_name()
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :internal_error],
        fn _, _, metadata, _ ->
          if metadata.name == name, do: send(test, {:internal_error, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      forward_calls(name)

      assert {true, "Cupel hit an internal error running this tool. Try again in a moment."} =
               conn
               |> viewer(@allowed, %{name: name, repo: Cupel.MCPTest.RaisingRepo})
               |> call_tool("search_traces", %{})

      assert_receive {:internal_error, %{function: :search_traces, kind: :error, reason: reason}}
      # The exception's module, never its message (gap analysis G2).
      assert reason == "RuntimeError"
      assert_receive {:mcp_call, _, %{tool: "search_traces", outcome: :tool_error}}
    end

    # Review #6 finding 10: a result the plug cannot encode is a tool error too.
    test "a result that cannot be encoded is a generic tool error, never an HTTP 500", %{
      conn: conn
    } do
      name = unique_name()
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :internal_error],
        fn _, _, metadata, _ ->
          if metadata.name == name, do: send(test, {:internal_error, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      forward_calls(name)

      config = %{name: name, repo: Cupel.MCPTest.UnencodableRepo, mcp_include_content: true}

      assert {true, "Cupel hit an internal error running this tool. Try again in a moment."} =
               conn
               |> viewer(@allowed, config)
               |> call_tool("get_trace", %{"trace_id" => "t1", "span_id" => "s1"})

      assert_receive {:internal_error, %{function: :tools_call, kind: :error, reason: reason}}
      # The exception's module, never the value it could not encode (gap analysis G2).
      assert reason =~ ~r/^[A-Z][A-Za-z0-9_.]*$/
      refute reason =~ "json"
      assert_receive {:mcp_call, _, %{tool: "get_trace", outcome: :tool_error}}
    end

    test "store errors are tool errors, never an HTTP 500", %{conn: conn} do
      assert {true, "Cupel could not reach the database. Try again in a moment."} =
               conn
               |> viewer(@allowed, %{repo: Cupel.Test.FailingRepo})
               |> call_tool("search_traces", %{})

      timeout = Load.timeout_message()

      assert {true, ^timeout} =
               conn
               |> viewer(@allowed, %{repo: Cupel.Test.TimeoutRepo})
               |> call_tool("usage_summary", %{})

      no_range = Load.timeout_no_range_message()

      assert {true, ^no_range} =
               conn
               |> viewer(@allowed, %{repo: Cupel.Test.TimeoutRepo})
               |> call_tool("get_trace", %{"trace_id" => "abc"})
    end
  end

  # TC-1.19.6
  test "each tools/call emits [:cupel, :mcp, :call] with its outcome", %{conn: conn} do
    name = unique_name()
    forward_calls(name)

    %{"result" => %{"content" => [%{"text" => text}]}} =
      conn
      |> viewer(@allowed, %{name: name})
      |> rpc("tools/call", %{"name" => "search_traces", "arguments" => %{}})
      |> json_response(200)

    assert_receive {:mcp_call, %{duration: d, result_bytes: bytes},
                    %{tool: "search_traces", outcome: :ok}}

    assert is_integer(d) and bytes == byte_size(text)

    conn |> viewer(@allowed, %{name: name}) |> call_tool("search_traces", %{"limit" => 0})
    assert_receive {:mcp_call, _, %{tool: "search_traces", outcome: :tool_error}}

    conn
    |> viewer(%{"can_view" => false}, %{name: name})
    |> rpc("tools/call", %{"name" => "search_traces", "arguments" => %{}})
    |> json_response(403)

    assert_receive {:mcp_call, %{result_bytes: 0}, %{tool: "search_traces", outcome: :refused}}
  end

  # G7: MCP 2025-06-18 Streamable HTTP, servers MUST validate Origin (DNS rebinding). The
  # test endpoint answers at http://www.example.com (port 80).
  describe "Origin validation" do
    @cross_origin "Cross-origin request refused: the Origin header does not match this server."

    defp with_origin(conn, origin), do: put_req_header(conn, "origin", origin)

    test "a foreign Origin is refused with 403 and -32001 before any tool runs", %{conn: conn} do
      name = unique_name()
      forward_calls(name)

      for origin <- [
            "http://evil.example",
            "http://www.example.com:4000",
            "https://www.example.com",
            "null",
            "not a url"
          ] do
        assert %{"id" => nil, "error" => %{"code" => -32_001, "message" => @cross_origin}} =
                 conn
                 |> viewer(@allowed, %{name: name})
                 |> with_origin(origin)
                 |> rpc("tools/call", %{"name" => "search_traces", "arguments" => %{}})
                 |> json_response(403),
               "expected #{inspect(origin)} to be refused"
      end

      # Refused before the body is read: no tools/call ran, refused or otherwise.
      refute_received {:mcp_call, _, _}

      # A GET and a notification are refused the same way.
      assert conn
             |> viewer()
             |> with_origin("http://evil.example")
             |> get("/mcp")
             |> Map.get(:status) ==
               403

      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer()
               |> with_origin("http://evil.example")
               |> rpc("notifications/initialized", nil, nil)
               |> json_response(403)
    end

    test "the request's own loopback origin and an absent Origin pass", %{conn: conn} do
      for {host, origin} <- [
            {"localhost", "http://localhost"},
            {"LOCALHOST", "http://localhost:80"},
            {"127.0.0.1", "http://127.0.0.1"},
            {"127.0.0.2", "http://127.0.0.2"}
          ] do
        assert %{"id" => 1, "result" => %{}} =
                 %{conn | host: host}
                 |> viewer()
                 |> with_origin(origin)
                 |> rpc("ping")
                 |> json_response(200)
      end

      assert %{"id" => 1, "result" => %{}} = conn |> viewer() |> rpc("ping") |> json_response(200)
    end

    # DNS rebinding: the attacker's page at evil.example resolves that name to the server,
    # so the browser sends Host and Origin both as evil.example. A non-loopback host is
    # attacker-chosen, so matching Origin to it proves nothing; only :allowed_origins does.
    test "an Origin equal to a non-loopback Host is refused (DNS rebinding)", %{conn: conn} do
      for {host, origin} <- [
            {"evil.example", "http://evil.example"},
            {"www.example.com", "http://www.example.com"},
            {"WWW.example.com", "http://www.example.com:80"}
          ] do
        assert %{"error" => %{"code" => -32_001, "message" => @cross_origin}} =
                 %{conn | host: host}
                 |> viewer()
                 |> with_origin(origin)
                 |> rpc("ping")
                 |> json_response(403)
      end
    end

    # An IPv6 host: URI drops the brackets from the Origin, while a server may report the
    # request's host as "::1" or "[::1]", in any case or spelling of the same address.
    test "an IPv6 Origin matches the request's IPv6 host and port only", %{conn: conn} do
      access =
        Cupel.Router.__mcp_options__(
          [allow_dev: true, config: {Cupel.Test.DashboardConfig, :build, []}],
          :dev,
          "/mcp"
        )

      ping = %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}

      call = fn host, origin ->
        conn
        |> Map.merge(%{host: host, port: 4000, method: "POST", body_params: ping})
        |> with_origin(origin)
        |> MCPPlug.call(access)
      end

      for host <- ["::1", "[::1]", "[0:0:0:0:0:0:0:1]"],
          origin <- ["http://[::1]:4000", "http://[0:0::1]:4000"] do
        assert call.(host, origin).status == 200, "#{origin} against host #{host}"
      end

      for {host, origin} <- [
            {"[FE80::1]", "http://[fe80::1]:4000"},
            {"::1", "http://[::2]:4000"},
            {"::1", "http://[::1]:4001"},
            {"[::1]", "http://localhost:4000"},
            {"::1", "http://[::1"}
          ] do
        resp = call.(host, origin)
        assert resp.status == 403, "#{origin} against host #{host}"
        assert %{"error" => %{"code" => -32_001}} = Jason.decode!(resp.resp_body)
      end

      # Through the router: the test adapter takes the host from an absolute URL.
      assert %{"result" => %{}} =
               conn
               |> viewer()
               |> with_origin("http://[::1]:4000")
               |> put_req_header("content-type", "application/json")
               |> post("http://[::1]:4000/mcp", Jason.encode!(ping))
               |> json_response(200)
    end

    test ":allowed_origins widens the check to the listed origins only", %{conn: conn} do
      ping = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

      for origin <- [
            "https://agent.example",
            "https://agent.example:443"
          ] do
        assert %{"result" => %{}} =
                 conn
                 |> viewer()
                 |> with_origin(origin)
                 |> raw(ping, "/mcp-origins")
                 |> json_response(200)
      end

      for origin <- [
            "http://agent.example",
            "https://agent.example:8443",
            "https://other.example",
            # the request's own, non-loopback origin: only a listed origin counts
            "http://www.example.com"
          ] do
        assert %{"error" => %{"code" => -32_001}} =
                 conn
                 |> viewer()
                 |> with_origin(origin)
                 |> raw(ping, "/mcp-origins")
                 |> json_response(403)
      end
    end

    test "cupel_mcp refuses a bad :allowed_origins at compile time" do
      for bad <- ["https://a.example", [:atom], ["no-scheme.example"], ["https://a.example/path"]] do
        assert_raise ArgumentError, ~r/:allowed_origins/, fn ->
          Cupel.Router.__mcp_options__([allowed_origins: bad], :test, "/mcp")
        end
      end

      access =
        Cupel.Router.__mcp_options__(
          [allowed_origins: ["HTTPS://Agent.Example", "http://localhost:3000"]],
          :test,
          "/mcp"
        )

      assert access.allowed_origins == [
               {"https", "agent.example", 443},
               {"http", "localhost", 3000}
             ]
    end
  end

  # G11: the trace tools read through the instance's :dashboard_store, as the dashboard
  # does, and the request clock is the instance's :now.
  describe "the store and the clock" do
    test "the trace tools call the configured dashboard_store", %{conn: conn} do
      scripted = viewer(conn, @allowed, %{dashboard_store: Cupel.Test.ScriptedStore})
      down = Load.unavailable_message()
      timeout = Load.timeout_no_range_message()

      assert {true, ^down} = call_tool(scripted, "search_traces", %{"model" => "__down__"})
      assert {true, ^timeout} = call_tool(scripted, "get_trace", %{"trace_id" => "__timeout__"})

      assert {true, ^down} =
               call_tool(
                 viewer(conn, @allowed, %{dashboard_store: DownUsageStore}),
                 "usage_summary",
                 %{}
               )
    end

    test "since counts back from the instance's :now", %{conn: conn} do
      store!(llm_trace(%{started_at: ~U[2020-01-01 00:00:00.000000Z]}, %{model: "m"}))
      then = fn -> ~U[2020-01-01 00:30:00Z] end

      assert {false, %{"total" => 0}} =
               conn |> viewer() |> call_tool("search_traces", %{"since" => "1h"})

      assert {false, %{"total" => 1}} =
               conn
               |> viewer(@allowed, %{now: then})
               |> call_tool("search_traces", %{"since" => "1h"})

      assert {false, %{"rows" => [%{"calls" => 1}]}} =
               conn
               |> viewer(@allowed, %{now: then})
               |> call_tool("usage_summary", %{"since" => "1h"})
    end
  end

  # G13: AC-1.19.3, every request runs the resolver, a notification included.
  describe "a notification" do
    test "from a refused viewer is refused, not accepted", %{conn: conn} do
      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer(%{"can_view" => false})
               |> rpc("notifications/initialized", nil, nil)
               |> json_response(403)

      assert %{"error" => %{"code" => -32_001}} =
               conn
               |> viewer()
               |> raw(Jason.encode!(%{"jsonrpc" => "2.0", "method" => "x"}), "/mcp-locked")
               |> json_response(403)

      resp = conn |> viewer() |> rpc("notifications/initialized", nil, nil)
      assert resp.status == 202
    end

    test "asks the resolver", %{conn: conn} do
      name = unique_name()
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :resolver, :error],
        fn _, _, metadata, _ ->
          if metadata.name == name, do: send(test, :resolver_asked)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      conn
      |> viewer(%{"raise" => true}, %{name: name})
      |> rpc("notifications/initialized", nil, nil)
      |> json_response(403)

      assert_receive :resolver_asked
    end
  end
end
