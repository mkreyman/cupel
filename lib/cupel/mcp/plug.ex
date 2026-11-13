defmodule Cupel.MCP.Plug do
  @moduledoc false

  # The MCP endpoint (US-1.19): the Streamable HTTP POST path of MCP 2025-06-18 without
  # sessions. Each POST carries one JSON-RPC 2.0 message and gets one JSON answer; no
  # Mcp-Session-Id is issued and a client's is ignored, so any node answers any request
  # and nothing is kept between requests. GET (the server-sent event stream) answers 405.
  #
  # Access is decided exactly as the dashboard decides it (Cupel.Web.Auth.check/2: the
  # resolver, allow_dev only in :dev), on every request, and every store call carries the
  # viewer's scopes. Nothing is logged; each tools/call emits [:cupel, :mcp, :call].

  @behaviour Plug

  import Plug.Conn

  alias Cupel.Config
  alias Cupel.InternalError
  alias Cupel.MCP.Result
  alias Cupel.MCP.Tools
  alias Cupel.Web.Auth

  @protocol_version "2025-06-18"
  @max_body 1_000_000

  @instructions "Cupel holds this app's LLM traces. Start with usage_summary to see where " <>
                  "tokens and cost go, search_traces to find calls, and get_trace for one " <>
                  "trace's spans. load_guide explains the tools and what a span holds. " <>
                  "For evals, list_experiments then compare_experiments with only_changed " <>
                  "to see what a change made better or worse."

  @cross_origin "Cross-origin request refused: the Origin header does not match this server."

  @impl Plug
  def init(access), do: access

  # G7: MCP 2025-06-18 (Streamable HTTP) says a server MUST validate Origin, so a web page
  # cannot reach a local endpoint by DNS rebinding. A request with an Origin header is
  # served only when the origin is in the mount's :allowed_origins, or the request's host is
  # loopback (localhost, 127.0.0.0/8, ::1) and the origin is that same host and port; any
  # other (a foreign site, "null", a malformed value) gets 403 before the body is read or
  # the resolver asked. The Host header is not trusted on its own: under rebinding the
  # attacker's name resolves to this server, so Host and Origin both name the attacker's
  # site and always match. A request without Origin (an agent, curl) passes: browsers
  # always send it on a cross-origin POST.
  @impl Plug
  def call(conn, access) do
    if origin_allowed?(conn, Map.get(access, :allowed_origins, [])),
      do: serve(conn, access),
      else: reply(conn, 403, error(nil, -32_001, @cross_origin))
  end

  defp serve(%Plug.Conn{method: "POST"} = conn, access) do
    case read_message(conn) do
      {:ok, message, conn} -> handle(conn, message, access)
      {:error, status, code, text, conn} -> reply(conn, status, error(nil, code, text))
    end
  end

  defp serve(conn, _access) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_resp(405, "")
    |> halt()
  end

  defp origin_allowed?(conn, allowed) do
    case get_req_header(conn, "origin") do
      [] ->
        true

      [value] ->
        case Cupel.Router.origin(value) do
          {:ok, {_scheme, host, port} = origin} ->
            origin in allowed or
              (loopback?(host) and host == Cupel.Router.host(conn.host) and port == conn.port)

          :error ->
            false
        end

      _many ->
        false
    end
  end

  # A host already in Cupel.Router.host/1's canonical form.
  defp loopback?("localhost"), do: true

  defp loopback?(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  ## Body

  # The host's pipeline may have parsed the JSON already (Plug.Parsers puts a top-level
  # array under "_json"); otherwise Cupel reads at most 1 MB and parses it itself.
  defp read_message(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} -> decode(body, conn)
      {:more, _partial, conn} -> {:error, 413, -32_600, "Request body larger than 1 MB.", conn}
      {:error, _reason} -> {:error, 400, -32_700, "Parse error.", conn}
    end
  end

  defp read_message(%Plug.Conn{body_params: %{"_json" => list}} = conn) when is_list(list),
    do: {:ok, list, conn}

  defp read_message(%Plug.Conn{body_params: params} = conn), do: {:ok, params, conn}

  defp decode(body, conn) do
    case Jason.decode(body) do
      {:ok, message} -> {:ok, message, conn}
      {:error, _} -> {:error, 200, -32_700, "Parse error.", conn}
    end
  end

  ## Dispatch

  defp handle(conn, message, _access) when is_list(message),
    do: reply(conn, 200, error(nil, -32_600, "Batches are not supported."))

  defp handle(conn, %{"jsonrpc" => "2.0", "method" => method} = message, access)
       when is_binary(method) do
    if Map.has_key?(message, "id") do
      request(conn, message, access)
    else
      notification(conn, access)
    end
  end

  defp handle(conn, message, _access),
    do: reply(conn, 200, error(id(message), -32_600, "Invalid Request."))

  defp request(conn, %{"id" => id, "method" => method} = message, access) do
    started = System.monotonic_time()

    case authorize(conn, access) do
      {:ok, context} ->
        answer(conn, id, method, Map.get(message, "params"), access, context, started)

      {:refused, status, text, name} ->
        if method == "tools/call", do: emit(name, tool_name(message), :refused, started, 0)
        reply(conn, status, error(id, -32_001, text))
    end
  end

  # A notification (notifications/initialized and the like) needs no answer, but the
  # resolver is asked first like for every request (AC-1.19.3, G13): a refused viewer gets
  # the refusal, never a 202.
  defp notification(conn, access) do
    case authorize(conn, access) do
      {:ok, _context} -> conn |> send_resp(202, "") |> halt()
      {:refused, status, text, _name} -> reply(conn, status, error(nil, -32_001, text))
    end
  end

  defp answer(conn, id, "initialize", _params, _access, _context, _started) do
    reply(
      conn,
      200,
      result(id, %{
        protocolVersion: @protocol_version,
        serverInfo: %{name: "cupel", version: version()},
        capabilities: %{tools: %{listChanged: false}},
        instructions: @instructions
      })
    )
  end

  defp answer(conn, id, "ping", _params, _access, _context, _started),
    do: reply(conn, 200, result(id, %{}))

  defp answer(conn, id, "tools/list", _params, access, _context, _started),
    do: reply(conn, 200, result(id, %{tools: Tools.list(access)}))

  defp answer(conn, id, "tools/call", %{"name" => name} = params, access, context, started)
       when is_binary(name) do
    args = Map.get(params, "arguments")
    max = context.config.mcp_max_result_bytes

    # A fault while running or encoding the tool is Cupel's own: a generic tool error and
    # [:cupel, :internal_error], never an HTTP 500 (AC-1.19.7, AC-1.21.5).
    internal = {Tools.internal_error_message(), true, :tool_error}

    {text, error?, outcome} =
      InternalError.safely(context.config.name, :tools_call, internal, fn ->
        case Tools.call(access, name, args, context) do
          {:ok, payload, list_key} -> {Result.encode(payload, list_key, max), false, :ok}
          {:tool_error, message} -> {cap(message, max), true, :tool_error}
          :unknown -> {"Unknown tool #{name}.", true, :tool_error}
        end
      end)

    emit(context.config.name, name, outcome, started, byte_size(text))
    reply(conn, 200, result(id, %{content: [%{type: "text", text: text}], isError: error?}))
  end

  defp answer(conn, id, "tools/call", _params, _access, _context, _started),
    do: reply(conn, 200, error(id, -32_602, "Invalid params: tools/call needs a name."))

  defp answer(conn, id, method, _params, _access, _context, _started),
    do: reply(conn, 200, error(id, -32_601, "Method not found: #{method}"))

  # Hardening #11 item 29: a tool error can carry a Postgres message that quotes a value
  # whole, so it is cut to the same cap as a result, on a UTF-8 boundary, ending in "…".
  @ellipsis "…"

  defp cap(text, max) when byte_size(text) <= max, do: text

  defp cap(text, max) do
    keep = max(max - byte_size(@ellipsis), 0)
    <<head::binary-size(^keep), _rest::binary>> = text

    case :unicode.characters_to_binary(head) do
      valid when is_binary(valid) -> valid <> @ellipsis
      {_incomplete_or_error, valid, _rest} -> valid <> @ellipsis
    end
  end

  ## Access

  defp authorize(conn, access) do
    case Auth.check(conn, access) do
      %{"allowed" => true, "scopes" => scopes} ->
        case Auth.build_config(access.config, session(conn)) do
          {:ok, config} -> {:ok, %{config: config, scopes: scopes, now: config.now.()}}
          {:error, :not_started} -> refused(conn, access, :not_started)
        end

      %{"reason" => reason} ->
        refused(conn, access, reason)
    end
  end

  defp refused(conn, access, :not_started),
    do: {:refused, 503, Auth.message(:not_started), instance_name(conn, access)}

  defp refused(conn, access, reason),
    do: {:refused, 403, Auth.message(reason), instance_name(conn, access)}

  defp instance_name(conn, access) do
    case Auth.build_config(access.config, session(conn)) do
      {:ok, %Config{name: name}} -> name
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp session(conn), do: Map.get(conn.private, :plug_session, %{})

  ## Replies

  defp result(id, result), do: %{jsonrpc: "2.0", id: id, result: result}

  defp error(id, code, message),
    do: %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}

  defp id(%{"id" => id}), do: id
  defp id(_), do: nil

  defp reply(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp tool_name(%{"params" => %{"name" => name}}) when is_binary(name), do: name
  defp tool_name(_), do: nil

  defp emit(name, tool, outcome, started, bytes) do
    :telemetry.execute(
      [:cupel, :mcp, :call],
      %{duration: System.monotonic_time() - started, result_bytes: bytes},
      %{name: name, tool: tool, outcome: outcome}
    )
  end

  defp version do
    case Application.spec(:cupel, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end
end
