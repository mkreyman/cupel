defmodule Cupel.MCPDatasetWriteTest do
  # The MCP write path (add_span_to_dataset) under the hardening #11 limits: dataset name
  # length (item 23).
  use Cupel.ConnCase, async: true

  alias Cupel.{Datasets, Store}

  @bad_name "Invalid argument dataset_name: Cupel cannot store this name (at most 200 characters and 800 bytes of text)."

  defp rpc(conn, method, params) do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", Jason.encode!(message))
    |> json_response(200)
  end

  defp call_tool(conn, name, args) do
    %{"result" => %{"content" => [%{"text" => text}], "isError" => error?}} =
      rpc(conn, "tools/call", %{"name" => name, "arguments" => args})

    case Jason.decode(text) do
      {:ok, decoded} -> {error?, decoded}
      {:error, _} -> {error?, text}
    end
  end

  defp viewer(conn, viewer \\ %{}),
    do: viewer_conn(conn, Map.merge(%{"can_view" => true, "scopes" => :all}, viewer))

  setup do
    [span] = trace(spans: 1, scope: "acme")
    assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
    %{span: span}
  end

  defp add(conn, span, extra),
    do:
      call_tool(
        conn,
        "add_span_to_dataset",
        Map.merge(%{"trace_id" => span.trace_id, "span_id" => span.span_id}, extra)
      )

  test "a dataset name over 200 characters is refused, creating nothing", %{conn: conn} = ctx do
    assert {true, @bad_name} =
             conn |> viewer() |> add(ctx.span, %{"dataset_name" => String.duplicate("x", 201)})

    assert {:ok, 0} = Datasets.count_datasets(config: config())

    assert {false, %{"outcome" => "created"}} =
             build_conn()
             |> viewer()
             |> add(ctx.span, %{"dataset_name" => String.duplicate("x", 200)})
  end

  test "tools/list states the name limit", %{conn: conn} do
    %{"result" => %{"tools" => tools}} = conn |> viewer() |> rpc("tools/list", %{})
    tool = Enum.find(tools, &(&1["name"] == "add_span_to_dataset"))
    assert tool["inputSchema"]["properties"]["dataset_name"]["maxLength"] == 200
  end
end
