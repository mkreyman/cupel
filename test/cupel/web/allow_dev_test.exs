defmodule Cupel.Web.AllowDevTest do
  # Hardening #11 item 19: allow_dev applies only to a request whose Host and peer are both
  # loopback. The MCP endpoint and the dashboard decide through the same Auth.check/2, so
  # a dev mount reached from elsewhere offers neither the dashboard nor query_sql.
  use Cupel.ConnCase, async: true

  alias Cupel.MCP.Plug, as: MCPPlug

  defp tools_list(conn) do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}

    conn
    |> Plug.Test.init_test_session(cupel_test_config: %{})
    |> put_req_header("content-type", "application/json")
    |> post("/dev-mcp", Jason.encode!(message))
  end

  test "a dev MCP mount answers a loopback request", %{conn: conn} do
    %{"result" => %{"tools" => tools}} =
      %{conn | host: "localhost"} |> tools_list() |> json_response(200)

    assert "query_sql" in Enum.map(tools, & &1["name"])
  end

  test "a dev MCP mount refuses a request by another host name or from another peer",
       %{conn: conn} do
    for conn <- [
          %{conn | host: "devbox.local"},
          %{conn | host: "0.0.0.0"},
          %{conn | host: "localhost", remote_ip: {192, 168, 1, 7}}
        ] do
      assert %{"error" => %{"code" => -32_001}} = conn |> tools_list() |> json_response(403)
    end
  end

  # loopback?/1 moved to Cupel.Router; it also reads 127.0.0.0/8 mapped into IPv6 as
  # loopback, which the Origin check now accepts like any other loopback spelling.
  test "the Origin check accepts a mapped loopback host and port", %{conn: conn} do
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
      |> put_req_header("origin", origin)
      |> MCPPlug.call(access)
    end

    assert call.("[::ffff:127.0.0.1]", "http://[::ffff:127.0.0.1]:4000").status == 200
    assert call.("[::ffff:127.0.0.1]", "http://[::ffff:127.0.0.1]:4001").status == 403
    assert call.("[::ffff:10.0.0.1]", "http://[::ffff:10.0.0.1]:4000").status == 403
  end

  test "loopback?/1 and loopback_ip?/1" do
    for host <- ["localhost", "127.0.0.1", "127.255.0.9", "::1", "::ffff:127.0.0.1"] do
      assert Cupel.Router.loopback?(host), host
    end

    for host <- ["0.0.0.0", "::", "10.0.0.1", "::ffff:10.0.0.1", "localhost.", "evil.example"] do
      refute Cupel.Router.loopback?(host), host
    end

    refute Cupel.Router.loopback_ip?(nil)
    refute Cupel.Router.loopback_ip?({0, 0, 0, 0})
  end
end
