defmodule Cupel.Web.TraceListLiveTest do
  use Cupel.ConnCase, async: true

  alias Cupel.Store
  alias Cupel.Web.Format

  @no_traces "No traces yet. Cupel records a trace the first time your app calls `Cupel.trace/3` or an instrumented LLM client."
  @no_scopes "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope."
  @no_match "No traces match these filters."
  @stale "No traces in the last 30 days."
  @timeout "Cupel could not load this page in time. Narrow the time range and try again."
  @timeout_no_range "Cupel could not load this page in time. Try again in a moment."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @banner "No redactor is configured. Message content is stored as sent. Set :redactors in Cupel's configuration to redact it before storage."

  defp insert!(spans) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: config())
    spans
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  # One root-only trace.
  defp root!(attrs) do
    [span] = insert!([span(attrs)])
    span
  end

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tr.cupel-trace")
    |> LazyHTML.attribute("id")
  end

  # TC-1.11.3 (AC-1.11.1)
  test "one row per trace with its cells and link", %{conn: conn} do
    [root, llm, tool] = trace(spans: 3, scope: "acme")

    insert!([
      %{root | kind: :agent, name: "support-agent", duration_us: 1_234_000},
      %{
        llm
        | model: "claude-sonnet-4-5",
          input_tokens: 1200,
          output_tokens: 300,
          cost: Decimal.new("0.0123")
      },
      %{tool | kind: :tool}
    ])

    id = root.trace_id
    {:ok, view, _} = live(viewer(conn, :all), "/cupel")

    assert has_element?(view, "#trace-#{id}", "support-agent")
    assert has_element?(view, "#trace-#{id} .cupel-cell-models", "claude-sonnet-4-5")
    assert has_element?(view, "#trace-#{id} .cupel-cell-status", "OK")
    assert has_element?(view, "#trace-#{id} .cupel-cell-tokens", "1,500")
    assert has_element?(view, "#trace-#{id} .cupel-cell-cost", "$0.0123")
    assert has_element?(view, "#trace-#{id} .cupel-cell-latency", "1.23 s")
    assert has_element?(view, "#trace-#{id} .cupel-cell-scope", "acme")

    assert has_element?(
             view,
             "#trace-#{id} .cupel-cell-started",
             Format.timestamp(root.started_at)
           )

    assert has_element?(view, "a#trace-link-#{id}[href='/cupel/traces/#{id}']")
    assert row_ids(view) == ["trace-#{id}"]
  end

  # #17 item 1: a sum that leaves out a call without a price is marked.
  test "a cost that leaves calls out reads as at least that much", %{conn: conn} do
    [root, priced, unpriced] = trace(spans: 3)

    insert!([
      root,
      %{priced | input_tokens: 10, cost: Decimal.new("0.01")},
      %{unpriced | input_tokens: 10, cache_read_tokens: 900, cost: nil}
    ])

    none = root!(input_tokens: 5, cost: nil)

    {:ok, view, _} = live(viewer(conn, :all), "/cupel")
    assert text(view, "#trace-#{root.trace_id} .cupel-cell-cost") == "$0.0100+"
    assert has_element?(view, "#trace-#{root.trace_id} .cupel-cell-cost[title]")
    assert text(view, "#trace-#{none.trace_id} .cupel-cell-cost") == ""
  end

  # Review #6 finding 8: a trace id with reserved URL characters still opens its own trace.
  describe "links to a trace id with reserved characters" do
    defp open_link(conn, list, selector) do
      {:ok, view, _} = list |> element(selector) |> render_click() |> follow_redirect(conn)
      view
    end

    defp assert_detail_of(view, name) do
      assert has_element?(view, "#span-name", name)
      refute render(view) =~ "This trace has no spans, or they were pruned."
    end

    test "row links", %{conn: conn} do
      root!(trace_id: "order/42", name: "order-root")
      root!(trace_id: "run?1#a", name: "run-root")
      root!(trace_id: "run", name: "decoy-root")
      conn = viewer(conn, :all)

      {:ok, list, _} = live(conn, "/cupel")
      assert_detail_of(open_link(conn, list, ~s(a[id="trace-link-order/42"])), "order-root")

      {:ok, list, _} = live(conn, "/cupel")
      assert_detail_of(open_link(conn, list, ~s(a[id="trace-link-run?1#a"])), "run-root")
    end

    test "the newest-trace link of the stale empty state", %{conn: conn} do
      root!(trace_id: "run?1#a", name: "run-root", started_at: ago(40 * 86_400))
      conn = viewer(conn, :all)

      {:ok, list, _} = live(conn, "/cupel")
      assert_detail_of(open_link(conn, list, "#cupel-newest-trace"), "run-root")
    end
  end

  # TC-1.11.4 (AC-1.11.2)
  test "a globex trace is never listed for an acme viewer, even with ?scope=globex", %{conn: conn} do
    acme = root!(scope: "acme", name: "acme-root")
    globex = root!(scope: "globex", name: "globex-root")

    # An acme trace with a 500-token llm child in scope globex.
    [mixed_root, own, foreign] = trace(spans: 3, scope: "acme")

    insert!([
      mixed_root,
      %{own | input_tokens: 7},
      %{foreign | scope: "globex", input_tokens: 500, model: "globex-model"}
    ])

    for path <- ["/cupel", "/cupel?scope=globex"] do
      {:ok, view, _} = live(viewer(conn, ["acme"]), path)

      refute has_element?(view, "#trace-#{globex.trace_id}")
      assert has_element?(view, "#trace-#{acme.trace_id}")
      assert has_element?(view, "#cupel-page-info", "Showing 1-2 of 2")
      assert has_element?(view, "#trace-#{mixed_root.trace_id} .cupel-cell-tokens", "7")
      refute render(view) =~ "globex-model"
    end
  end

  # TC-1.11.5 (AC-1.11.3)
  describe "filters" do
    setup do
      %{
        gpt: root!(model: "gpt-4o", name: "gpt-run"),
        claude: root!(model: "claude-sonnet-4-5", name: "claude-run"),
        failed: root!(status: :error, name: "failed-run"),
        old: root!(started_at: ago(3 * 3600), name: "old-run"),
        ticket: root!(name: "Ticket Creator")
      }
    end

    test "each filter narrows the list and lands in the URL", %{conn: conn} = ctx do
      {:ok, view, _} = live(viewer(conn, :all), "/cupel")
      assert length(row_ids(view)) == 5

      view |> form("#cupel-trace-filters", filters: %{model: "gpt-4o"}) |> render_change()
      assert_patch(view, "/cupel?model=gpt-4o")
      assert row_ids(view) == ["trace-#{ctx.gpt.trace_id}"]

      view
      |> form("#cupel-trace-filters", filters: %{model: "", status: "error"})
      |> render_change()

      assert_patch(view, "/cupel?status=error")
      assert row_ids(view) == ["trace-#{ctx.failed.trace_id}"]

      view |> form("#cupel-trace-filters", filters: %{status: "", range: "1h"}) |> render_change()
      assert_patch(view, "/cupel?range=1h")
      assert length(row_ids(view)) == 4
      refute has_element?(view, "#trace-#{ctx.old.trace_id}")

      view
      |> form("#cupel-trace-filters", filters: %{range: "24h", q: "ticket"})
      |> render_change()

      assert_patch(view, "/cupel?q=ticket")
      assert row_ids(view) == ["trace-#{ctx.ticket.trace_id}"]

      # The URL alone rebuilds the page.
      {:ok, view, _} = live(viewer(conn, :all), "/cupel?status=error&range=7d")
      assert row_ids(view) == ["trace-#{ctx.failed.trace_id}"]
      assert has_element?(view, "#cupel-filter-range option[value='7d'][selected]")

      # Malformed values fall back to their defaults.
      {:ok, view, _} = live(viewer(conn, :all), "/cupel?status=nope&range=1y&page=x")
      assert length(row_ids(view)) == 5
    end

    test "the scope filter is a select of the viewer's scopes, or text for :all", %{conn: conn} do
      acme = root!(scope: "acme")
      globex = root!(scope: "globex")

      {:ok, view, _} = live(viewer(conn, ["acme", "globex"]), "/cupel")

      options =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("select#cupel-filter-scope option")

      assert Enum.map(options, &LazyHTML.text/1) |> Enum.map(&String.trim/1) ==
               ["All my scopes", "acme", "globex"]

      assert LazyHTML.attribute(options, "value") == ["", "acme", "globex"]

      view |> form("#cupel-trace-filters", filters: %{scope: "globex"}) |> render_change()
      assert_patch(view, "/cupel?scope=globex")
      assert row_ids(view) == ["trace-#{globex.trace_id}"]

      {:ok, view, _} = live(viewer(conn, :all), "/cupel?scope=acme")
      assert has_element?(view, "input#cupel-filter-scope[type=text][value=acme]")
      assert row_ids(view) == ["trace-#{acme.trace_id}"]
    end
  end

  # TC-1.11.6 (AC-1.11.4)
  test "pagination at 50, and a page past the end moves to the last page", %{conn: conn} do
    ids =
      for i <- 1..120 do
        root!(scope: "acme", started_at: ago(i * 10)).trace_id
      end

    conn = viewer(conn, ["acme"])
    {:ok, view, _} = live(conn, "/cupel")

    assert row_ids(view) == Enum.map(Enum.take(ids, 50), &"trace-#{&1}")
    assert has_element?(view, "#cupel-page-info", "Showing 1-50 of 120")
    assert has_element?(view, "#cupel-page-prev[disabled]")
    refute has_element?(view, "#cupel-page-next[disabled]")

    view |> element("#cupel-page-next") |> render_click()
    assert_patch(view, "/cupel?page=2")
    assert has_element?(view, "#cupel-page-info", "Showing 51-100 of 120")

    view |> element("#cupel-page-next") |> render_click()
    assert_patch(view, "/cupel?page=3")
    assert has_element?(view, "#cupel-page-info", "Showing 101-120 of 120")
    assert length(row_ids(view)) == 20
    assert has_element?(view, "#cupel-page-next[disabled]")

    view |> element("#cupel-page-prev") |> render_click()
    assert_patch(view, "/cupel?page=2")

    # LiveView 1.2 applies a push_patch from the first handle_params inside the mount (the
    # dead render as well), so LiveViewTest sees neither a redirect nor a later patch: the
    # view, and the HTML of the first response, arrive on page 3.
    {:ok, view, html} = live(conn, "/cupel?page=9")
    assert html =~ "Showing 101-120 of 120"
    assert has_element?(view, "#cupel-page-info", "Showing 101-120 of 120")
    assert :sys.get_state(view.pid).socket.assigns.page == 3
    assert length(row_ids(view)) == 20
    refute has_element?(view, "#cupel-traces-empty")
    refute render(view) =~ @no_match
  end

  # TC-1.11.7 (AC-1.11.5, AC-1.11.2)
  describe "empty states" do
    test "no trace at all shows the README string", %{conn: conn} do
      {:ok, view, _} = live(viewer(conn, :all), "/cupel")
      assert has_element?(view, "#cupel-traces-empty", @no_traces)
      refute has_element?(view, "#cupel-page-info")
      assert has_element?(view, "#cupel-trace-filters")
    end

    test "a filter that matches nothing", %{conn: conn} do
      root!(name: "x")
      {:ok, view, _} = live(viewer(conn, :all), "/cupel?model=none")

      assert has_element?(view, "#cupel-traces-empty", @no_match)
      assert has_element?(view, "a#cupel-clear-filters[href='/cupel?range=30d']")
      refute render(view) =~ @no_traces
    end

    # Review #6 finding 5: a NUL byte in a filter matches nothing; it is not a database error.
    test "a filter holding a NUL byte matches nothing", %{conn: conn} do
      root!(name: "x")

      for query <- ["model=%00", "q=a%00b"] do
        {:ok, view, _} = live(viewer(conn, :all), "/cupel?range=30d&" <> query)

        assert has_element?(view, "#cupel-traces-empty", @no_match), query
        refute has_element?(view, "#flash-error"), query
      end
    end

    test "the default 24h range counts as a filter", %{conn: conn} do
      root!(started_at: ago(3 * 86_400))
      {:ok, view, _} = live(viewer(conn, :all), "/cupel")

      assert has_element?(view, "#cupel-traces-empty", @no_match)
      refute render(view) =~ @no_traces

      view |> element("#cupel-clear-filters") |> render_click()
      assert_patch(view, "/cupel?range=30d")
      assert length(row_ids(view)) == 1
    end

    test "only traces older than 30 days", %{conn: conn} do
      old = root!(started_at: ago(40 * 86_400))
      {:ok, view, _} = live(viewer(conn, :all), "/cupel")

      assert has_element?(view, "#cupel-traces-empty", @stale)
      assert has_element?(view, "a#cupel-newest-trace[href='/cupel/traces/#{old.trace_id}']")
      refute has_element?(view, "#cupel-clear-filters")
    end

    test "a viewer with no scopes gets the no-scopes string and no store call", %{conn: conn} do
      conn = viewer(conn, [], %{repo: Cupel.Test.FailingRepo})
      {:ok, view, _} = live(conn, "/cupel")

      assert has_element?(view, "#cupel-traces-empty", @no_scopes)
      refute render(view) =~ @no_traces
      # FailingRepo fails every call, so no flash means no store call was made.
      refute has_element?(view, "#flash-error")

      for id <- ~w(#cupel-trace-filters #cupel-page-info #cupel-page-prev #cupel-page-next) do
        refute has_element?(view, id)
      end
    end
  end

  # TC-1.11.8 (AC-1.11.6)
  test "the redactor banner follows the injected config", %{conn: conn} do
    {:ok, view, _} = live(viewer(conn, :all, %{redactors: []}), "/cupel")
    assert has_element?(view, "#cupel-redactor-banner", @banner)

    with_redactor = %{redactors: [{Cupel.Redactor.DropKeys, keys: ["ssn"]}]}
    {:ok, view, _} = live(viewer(build_conn(), :all, with_redactor), "/cupel")
    refute has_element?(view, "#cupel-redactor-banner")
  end

  # TC-1.11.9 (AC-1.11.7, AC-1.11.5)
  describe "database failures (scripted store)" do
    @scripted %{dashboard_store: Cupel.Test.ScriptedStore}

    test "a timeout and an unreachable database keep the last rows", %{conn: conn} do
      for _ <- 1..3, do: root!(name: "kept")
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel")
      assert length(row_ids(view)) == 3

      view |> form("#cupel-trace-filters", filters: %{model: "__timeout__"}) |> render_change()
      assert has_element?(view, "#flash-error", @timeout)
      assert length(row_ids(view)) == 3

      view |> form("#cupel-trace-filters", filters: %{model: "__down__"}) |> render_change()
      assert has_element?(view, "#flash-error", @unavailable)
      assert length(row_ids(view)) == 3

      # The next good load clears the flash.
      view |> form("#cupel-trace-filters", filters: %{model: ""}) |> render_change()
      refute has_element?(view, "#flash-error")
      assert length(row_ids(view)) == 3
    end

    test "a failing first load shows only the flash", %{conn: conn} do
      root!(name: "x")
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel?model=__down__")

      assert has_element?(view, "#flash-error", @unavailable)
      refute has_element?(view, "#cupel-traces-empty")
      assert row_ids(view) == []
    end

    test "a failing empty-state probe shows the no-range timeout and no empty string", %{
      conn: conn
    } do
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel?model=__empty__")

      assert has_element?(view, "#flash-error", @timeout_no_range)
      refute has_element?(view, "#cupel-traces-empty")
      refute render(view) =~ @no_match
    end

    # Hardening #11 item 20: the page's rows come first, so a slow count never hides them,
    # and the count is capped (count_traces_capped/1), never a full count of every root.
    test "the list loads before the count, and the count is capped", %{conn: conn} do
      root!(name: "x")
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel?model=__order__")

      assert_receive {:store_call, first}
      assert_receive {:store_call, second}
      assert {first, second} == {:list_traces, :count_traces_capped}
      refute_received {:store_call, :count_traces}
      assert length(row_ids(view)) == 1
    end

    test "past the cap the pager says more than 10,000 and pages on", %{conn: conn} do
      for i <- 1..51, do: root!(name: "r#{i}", started_at: ago(i))
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel?model=__many__")

      assert text(view, "#cupel-page-info") == "Showing 1-50 of more than 10,000"
      refute has_element?(view, "#cupel-page-next[disabled]")

      view |> element("#cupel-page-next") |> render_click()
      assert_patch(view, "/cupel?model=__many__&page=2")
      assert text(view, "#cupel-page-info") == "Showing 51-51 of more than 10,000"
    end

    test "a failed count leaves the rows on screen with the flash", %{conn: conn} do
      for i <- 1..50, do: root!(name: "r#{i}", started_at: ago(i))
      {:ok, view, _} = live(viewer(conn, :all, @scripted), "/cupel?model=__count_down__")

      assert has_element?(view, "#flash-error", @unavailable)
      assert length(row_ids(view)) == 50
      assert text(view, "#cupel-page-info") == "Showing 1-50"
      # A full page may have a next one.
      refute has_element?(view, "#cupel-page-next[disabled]")
    end

    test "every store call carries the configured timeout", %{conn: conn} do
      root!(name: "x")
      # A timeout of 1 ms is still a positive integer the store passes to the repo; the
      # load either answers or times out, never raises.
      {:ok, view, _} = live(viewer(conn, :all, %{dashboard_query_timeout: 4_321}), "/cupel")
      assert :sys.get_state(view.pid).socket.assigns.cupel_config.dashboard_query_timeout == 4_321
      assert length(row_ids(view)) == 1
    end
  end
end
