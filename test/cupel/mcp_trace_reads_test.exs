defmodule Cupel.MCPTraceReadsTest do
  # Hardening #11 items 18 and 20 on the MCP side: get_trace lists spans without reading
  # their content and reads one span's content on its own; search_traces counts with the
  # capped count, never a full count of every root.
  use Cupel.ConnCase, async: true

  alias Cupel.Store

  @not_visible "No trace with that id is visible to you."

  defp rpc(conn, name, args) do
    message = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => args}
    }

    %{"result" => %{"content" => [%{"text" => text}], "isError" => error?}} =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(message))
      |> json_response(200)

    case Jason.decode(text) do
      {:ok, decoded} -> {error?, decoded}
      {:error, _} -> {error?, text}
    end
  end

  defp viewer(conn, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => :all}, config)

  defp scripted(conn), do: viewer(conn, %{dashboard_store: Cupel.Test.ScriptedStore})

  describe "get_trace" do
    test "the span list reads no content", %{conn: conn} do
      assert {true, @not_visible} =
               conn |> scripted() |> rpc("get_trace", %{"trace_id" => "__record__"})

      assert_receive {:get_trace_opts, opts}
      assert opts[:content] == :errors
    end

    test "one span is read on its own, not found in the whole trace", %{conn: conn} do
      args = %{"trace_id" => "__span_record__", "span_id" => "s1"}
      assert {true, @not_visible} = conn |> scripted() |> rpc("get_trace", args)
      assert_receive {:get_span_opts, opts}
      assert Keyword.has_key?(opts, :scopes)
    end

    test "a span past the 2,000-span list cap is still readable", %{conn: conn} do
      [root | _] = spans = trace(spans: 2_001, scope: "acme")
      assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: config())
      last = List.last(spans)

      assert {false, %{"truncated" => true}} =
               conn |> viewer() |> rpc("get_trace", %{"trace_id" => root.trace_id})

      assert {false, %{"span" => %{"span_id" => span_id}}} =
               build_conn()
               |> viewer()
               |> rpc("get_trace", %{"trace_id" => root.trace_id, "span_id" => last.span_id})

      assert span_id == last.span_id
    end
  end

  describe "search_traces" do
    test "counts with the capped count", %{conn: conn} do
      assert {false, %{"total" => 0, "total_capped" => false}} =
               conn |> scripted() |> rpc("search_traces", %{"model" => "__order__"})

      assert_receive {:store_call, :count_traces_capped}
      refute_received {:store_call, :count_traces}
    end

    test "past the cap the total is 10,000 and marked capped", %{conn: conn} do
      assert {false, %{"total" => 10_000, "total_capped" => true}} =
               conn |> scripted() |> rpc("search_traces", %{"model" => "__many__"})
    end

    test "the tool description states the cap", %{conn: conn} do
      message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}

      %{"result" => %{"tools" => tools}} =
        conn
        |> viewer()
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", Jason.encode!(message))
        |> json_response(200)

      tool = Enum.find(tools, &(&1["name"] == "search_traces"))
      assert tool["description"] =~ "at most 10,000"
    end
  end
end
