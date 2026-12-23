defmodule Cupel.Web.TraceDetailLiveTest do
  use Cupel.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Cupel.Store

  @not_found "This trace has no spans, or they were pruned."
  @timeout_no_range "Cupel could not load this page in time. Try again in a moment."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @scripted %{dashboard_store: Cupel.Test.ScriptedStore}

  defp insert!(spans) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: config())
    spans
  end

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp path(trace_id), do: "/cupel/traces/#{trace_id}"

  defp at(base, ms), do: DateTime.add(base, ms, :millisecond)

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  defp select_span(view, span_id) do
    view |> element("#span-select-#{span_id}") |> render_click()
  end

  # The trace of TC-1.12.2: agent root A; llm B (child of A, 10 ms in); tool C (child of
  # A, 5 ms in, error); D whose parent is not stored.
  defp agent_trace(attrs \\ []) do
    t0 = DateTime.add(DateTime.utc_now(), -60, :second)
    trace_id = hex_id(16)
    base = Keyword.merge([trace_id: trace_id, scope: "acme"], attrs)

    a = span(base ++ [kind: :agent, name: "support-agent", started_at: t0, duration_us: 2_000])

    b =
      span(
        base ++
          [
            parent_span_id: a.span_id,
            kind: :llm,
            name: "chat claude",
            started_at: at(t0, 10),
            duration_us: 1_500,
            model: "claude-sonnet-4-5",
            provider: "anthropic",
            input_tokens: 1200,
            output_tokens: 300,
            cache_read_tokens: 45_000,
            cost: Decimal.new("0.0123"),
            input: [
              %{"role" => "system", "content" => "You are support"},
              %{"role" => "user", "content" => "<script>alert(1)</script>"}
            ],
            output: %{"role" => "assistant", "content" => "Opening a ticket."}
          ]
      )

    c =
      span(
        base ++
          [
            parent_span_id: a.span_id,
            kind: :tool,
            name: "create_ticket",
            started_at: at(t0, 5),
            duration_us: 900,
            status: :error,
            error: "timeout calling create_ticket",
            input: %{"title" => "Printer"},
            output: %{"id" => 42}
          ]
      )

    d =
      span(
        base ++
          [parent_span_id: hex_id(8), kind: :chain, name: "orphan", started_at: at(t0, 20)]
      )

    insert!([a, b, c, d])
    %{trace_id: trace_id, a: a, b: b, c: c, d: d}
  end

  # TC-1.12.2 (AC-1.12.1)
  test "tree nesting, sibling order, orphan at top level", %{conn: conn} do
    %{trace_id: id, a: a, b: b, c: c, d: d} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path(id))

    # C started before B, so it comes first among A's children.
    assert has_element?(view, "#span-#{a.span_id} #span-#{c.span_id} + #span-#{b.span_id}")
    assert has_element?(view, "ul.cupel-tree > #span-#{a.span_id}")
    assert has_element?(view, "ul.cupel-tree > #span-#{d.span_id}")
    refute has_element?(view, "#span-#{a.span_id} #span-#{d.span_id}")

    assert has_element?(view, "#span-select-#{c.span_id}", "Error")
    refute has_element?(view, "#span-select-#{b.span_id}", "Error")
    assert has_element?(view, "#span-select-#{a.span_id}", "support-agent")
    assert has_element?(view, "#span-select-#{a.span_id}", "agent")
    assert has_element?(view, "#span-select-#{a.span_id}", "2.0 ms")
  end

  # TC-1.12.2 (AC-1.12.1): bad data never hides a span.
  test "spans in a parent cycle still render", %{conn: conn} do
    trace_id = hex_id(16)
    root = span(trace_id: trace_id, name: "root")
    x_id = hex_id(8)
    y_id = hex_id(8)
    x = span(trace_id: trace_id, span_id: x_id, parent_span_id: y_id, name: "x")
    y = span(trace_id: trace_id, span_id: y_id, parent_span_id: x_id, name: "y")
    self_parent = span(trace_id: trace_id, name: "self")
    self_parent = %{self_parent | parent_span_id: self_parent.span_id}
    insert!([root, x, y, self_parent])

    {:ok, view, _} = live(viewer(conn, :all), path(trace_id))

    for span <- [root, x, y, self_parent] do
      assert has_element?(view, "#span-#{span.span_id}")
    end
  end

  # TC-1.12.4 (AC-1.12.3)
  test "selecting a span fills the panel; no or bad span param falls back", %{conn: conn} do
    %{trace_id: id, b: b, c: c} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path(id))

    # C is the only error span.
    assert has_element?(view, "#cupel-span-panel #span-name", "create_ticket")

    select_span(view, b.span_id)
    assert_patch(view, path(id) <> "?span=#{b.span_id}")
    assert has_element?(view, "#span-name", "chat claude")
    assert has_element?(view, "#span-kind", "llm")
    assert has_element?(view, "#span-model", "claude-sonnet-4-5")
    assert has_element?(view, "#span-provider", "anthropic")
    assert has_element?(view, "#span-input-tokens", "1,200")
    assert has_element?(view, "#span-output-tokens", "300")
    # Shown only for a span that has them (#17).
    assert has_element?(view, "#span-cache-read-tokens", "45,000")
    refute has_element?(view, "#span-cache-write-tokens")
    assert has_element?(view, "#span-cost", "$0.0123")
    assert has_element?(view, "#span-duration", "1.5 ms")
    assert has_element?(view, "#span-status", "OK")
    refute has_element?(view, "#span-error")
    assert has_element?(view, "#span-select-#{b.span_id}[aria-current='true']")

    select_span(view, c.span_id)
    assert_patch(view, path(id) <> "?span=#{c.span_id}")
    assert has_element?(view, "#span-status", "Error")
    assert text(view, "#span-error") == "timeout calling create_ticket"

    {:ok, view, _} = live(viewer(conn, :all), path(id) <> "?span=ffff")
    assert has_element?(view, "#span-name", "create_ticket")

    [root, child] = insert!(trace(spans: 2, scope: "acme"))
    {:ok, view, _} = live(viewer(conn, :all), path(root.trace_id))
    assert has_element?(view, "#span-name", root.name)
    refute has_element?(view, "#span-name", child.name)
  end

  # TC-1.12.4 (AC-1.12.3), hardening #11 item 18: selecting reads that one span, never the
  # trace again; the tree's summary still names a span pruned since the page loaded.
  test "selecting a span reads only that span", %{conn: conn} do
    %{trace_id: id, b: b, c: c} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path(id))

    Repo.delete_all(from(s in Cupel.Span, where: s.trace_id == ^id and s.span_id != ^c.span_id))
    select_span(view, b.span_id)

    assert has_element?(view, "#span-name", "chat claude")
    assert text(view, "#span-gone") == "This span is no longer stored, so its content is gone."
    refute has_element?(view, "#span-input-message-0")

    # The span still stored loads in full.
    select_span(view, c.span_id)
    refute has_element?(view, "#span-gone")
    assert text(view, "#span-error") == "timeout calling create_ticket"
  end

  # Hardening #11 item 18: the tree is built from summary columns, so the LiveView keeps no
  # span's content but the selected one's, cut to 100 KB.
  test "the loaded tree holds no span content", %{conn: conn} do
    %{trace_id: id, b: b} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path(id) <> "?span=#{b.span_id}")

    %{spans: spans, panel: panel} = :sys.get_state(view.pid).socket.assigns

    assert map_size(spans) == 4

    for span <- Map.values(spans) do
      assert {span.input, span.output, span.error} == {nil, nil, nil}
      assert span.attributes == %{}
    end

    assert has_element?(view, "#span-input-message-1", "<script>alert(1)</script>")
    assert panel.id == b.span_id
  end

  # Hardening #11 item 18: a failed read of the selected span shows the error flash and the
  # panel's summary, never the gone note.
  test "a failed span read shows the flash", %{conn: conn} do
    for {id, message} <- [
          {"__span_timeout__", @timeout_no_range},
          {"__span_down__", @unavailable}
        ] do
      {:ok, view, _} = live(viewer(conn, :all, @scripted), path(id))

      assert text(view, "#flash-error") == message
      assert has_element?(view, "#span-name", "scripted")
      refute has_element?(view, "#span-gone")
    end
  end

  # Hardening #11 item 18: the span read gets the viewer's scopes and the timeout too.
  test "get_span gets the viewer's scopes and the configured timeout", %{conn: conn} do
    config = Map.put(@scripted, :dashboard_query_timeout, 1_234)
    {:ok, _view, _} = live(viewer(conn, ["globex"], config), path("__span_record__"))

    assert_receive {:get_span_opts, opts}
    assert opts[:scopes] == ["globex"]
    assert opts[:timeout] == 1_234
  end

  # TC-1.12.5 (AC-1.12.4)
  test "messages, tool arguments and results, escaping", %{conn: conn} do
    %{trace_id: id, a: a, b: b, c: c} = agent_trace()

    e =
      span(
        trace_id: id,
        scope: "acme",
        parent_span_id: a.span_id,
        kind: :llm,
        name: "exporter-shaped",
        started_at: DateTime.add(DateTime.utc_now(), -30, :second),
        input: [
          %{"role" => "user", "parts" => [%{"type" => "text", "content" => "Create a ticket"}]}
        ],
        output: %{
          "role" => "assistant",
          "parts" => [
            %{"type" => "text", "content" => "Done"},
            %{"type" => "tool_call", "name" => "create_ticket"}
          ]
        }
      )

    insert!([e])
    {:ok, view, _} = live(viewer(conn, :all), path(id))

    select_span(view, b.span_id)
    assert has_element?(view, "#span-input-message-0 .cupel-message-role", "system")
    assert has_element?(view, "#span-input-message-0", "You are support")
    assert has_element?(view, "#span-input-message-1 .cupel-message-role", "user")
    assert text(view, "#span-input-message-1 .cupel-message-text") == "<script>alert(1)</script>"
    assert has_element?(view, "#span-output-message-0", "Opening a ticket.")

    panel = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#cupel-span-panel")
    assert panel |> LazyHTML.query("script") |> Enum.count() == 0

    select_span(view, c.span_id)
    assert has_element?(view, "#cupel-span-panel h3", "Arguments")
    assert has_element?(view, "#cupel-span-panel h3", "Result")

    assert text(view, "pre#span-input-value") ==
             Jason.encode!(%{"title" => "Printer"}, pretty: true)

    assert text(view, "pre#span-output-value") == Jason.encode!(%{"id" => 42}, pretty: true)

    select_span(view, e.span_id)
    assert has_element?(view, "#cupel-span-panel h3", "Input")
    assert has_element?(view, "#span-input-message-0 .cupel-message-role", "user")
    assert has_element?(view, "#span-input-message-0", "Create a ticket")
    assert has_element?(view, "#span-output-message-0 .cupel-message-role", "assistant")
    assert has_element?(view, "#span-output-message-0", "Done")
    # A part that is not text shows as JSON.
    assert has_element?(view, "#span-output-message-0 pre", ~s("type": "tool_call"))
  end

  # TC-1.12.6 (AC-1.12.9)
  describe "the 100 KB cut" do
    defp one_span(conn, output) do
      [span] = insert!([span(scope: "acme", output: output)])
      {:ok, view, _} = live(viewer(conn, :all), path(span.trace_id))
      view
    end

    test "a 412 KB output is cut at 100 KB", %{conn: conn} do
      view = one_span(conn, String.duplicate("a", 421_888))

      assert text(view, "#span-truncated-output") == "Showing the first 100 KB of 412 KB."
      assert byte_size(text(view, "pre#span-output-value")) == 102_400
    end

    test "a writer marker with a 64 KB head", %{conn: conn} do
      head = String.duplicate("h", 65_536)
      view = one_span(conn, %{"cupel.truncated" => true, "bytes" => 512_000, "head" => head})

      assert text(view, "#span-truncated-output") == "Showing the first 64 KB of 500 KB."
      assert text(view, "pre#span-output-value") == head
    end

    test "a marker whose head is over 100 KB is cut too", %{conn: conn} do
      head = String.duplicate("h", 204_800)
      view = one_span(conn, %{"cupel.truncated" => true, "bytes" => 1_048_576, "head" => head})

      assert text(view, "#span-truncated-output") == "Showing the first 100 KB of 1024 KB."
      assert byte_size(text(view, "pre#span-output-value")) == 102_400
    end

    # G28 (AC-1.12.9, AC-1.18.6): the headless marker the writer stores for a struct or a
    # tuple reads as a size, not as raw marker JSON.
    test "a headless writer marker shows only its stored size", %{conn: conn} do
      view = one_span(conn, %{"cupel.truncated" => true, "bytes" => 512_000})

      assert text(view, "#span-truncated-output") ==
               "Cupel stored only the size of this value: 500 KB."

      refute has_element?(view, "pre#span-output-value")
      refute render(view) =~ "cupel.truncated"
    end

    test "a value under 100 KB has no note", %{conn: conn} do
      view = one_span(conn, %{"answer" => "short"})

      refute has_element?(view, "#span-truncated-output")
      assert has_element?(view, "pre#span-output-value", ~s("answer": "short"))
    end
  end

  # TC-1.12.8 (AC-1.12.5)
  test "timeout and unreachable database show the flash, not the empty state", %{conn: conn} do
    for {id, message} <- [{"__timeout__", @timeout_no_range}, {"__down__", @unavailable}] do
      {:ok, view, _} = live(viewer(conn, :all, @scripted), path(id))

      assert text(view, "#flash-error") == message
      refute render(view) =~ "Narrow the time range"
      refute has_element?(view, "#cupel-trace-empty")
      assert has_element?(view, "#cupel-back[href='/cupel']")
    end
  end

  # TC-1.12.8 (AC-1.12.5): the store is given the viewer's scopes and the timeout.
  test "get_trace gets the viewer's scopes and the configured timeout", %{conn: conn} do
    config = Map.put(@scripted, :dashboard_query_timeout, 1_234)
    {:ok, _view, _} = live(viewer(conn, ["globex"], config), path("__record__"))

    assert_receive {:get_trace_opts, opts}
    assert opts[:scopes] == ["globex"]
    assert opts[:timeout] == 1_234

    # A real repo timing out reaches the same flash.
    %{trace_id: id} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all, %{repo: Cupel.Test.TimeoutRepo}), path(id))
    assert text(view, "#flash-error") == @timeout_no_range
  end

  # TC-1.12.7 (AC-1.12.6)
  test "no-spans, pruned and cross-scope traces render identically", %{conn: conn} do
    %{trace_id: globex} = agent_trace(scope: "globex")
    %{trace_id: pruned} = agent_trace(scope: "acme")
    Repo.delete_all(from(s in Cupel.Span, where: s.trace_id == ^pruned))
    missing = hex_id(16)

    mains =
      for id <- [globex, pruned, missing] do
        {:ok, view, _} = live(viewer(conn, ["acme"]), path(id))

        assert text(view, "#cupel-trace-empty") == @not_found
        assert has_element?(view, "#cupel-back[href='/cupel']")
        refute has_element?(view, "#flash-error")

        view |> element("#cupel-main") |> render() |> String.replace(id, "<id>")
      end

    assert [same] = Enum.uniq(mains)
    refute same =~ "globex"
  end

  # Review #6 finding 5: a NUL byte in the id is not found, not a database error.
  test "a trace id with a NUL byte gets the not-found page", %{conn: conn} do
    agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path("abc%00"))

    assert text(view, "#cupel-trace-empty") == @not_found
    refute has_element?(view, "#flash-error")
  end

  # TC-1.12.7 (AC-1.12.6): a viewer with no scope gets the same page and no read.
  test "a viewer with no scope gets the not-found page without a store call", %{conn: conn} do
    %{trace_id: id} = agent_trace()

    {:ok, view, _} = live(viewer(conn, [], %{repo: Cupel.Test.FailingRepo}), path(id))

    assert text(view, "#cupel-trace-empty") == @not_found
    refute has_element?(view, "#flash-error")
  end

  # AC-1.12.7: every node with children has a toggle, expanded at first.
  test "a node with children has an expanded toggle; a leaf has none", %{conn: conn} do
    %{trace_id: id, a: a, b: b} = agent_trace()
    {:ok, view, _} = live(viewer(conn, :all), path(id))

    assert has_element?(
             view,
             "#span-toggle-#{a.span_id}[aria-expanded='true'][aria-controls='span-children-#{a.span_id}']"
           )

    assert has_element?(view, "#span-children-#{a.span_id} #span-#{b.span_id}")
    refute has_element?(view, "#span-toggle-#{b.span_id}")
  end

  test "the trace list links here", %{conn: conn} do
    %{trace_id: id} = agent_trace()
    conn = viewer(conn, :all)
    {:ok, list, _} = live(conn, "/cupel")

    {:ok, view, _} =
      list |> element("#trace-link-#{id}") |> render_click() |> follow_redirect(conn)

    assert has_element?(view, "#span-name")
  end
end
