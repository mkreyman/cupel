defmodule Cupel.Web.TraceListLive do
  @moduledoc false

  # The trace list at the mount root: one row per trace (its root span), filtered by URL
  # params and paged 50 at a time. handle_params/3 is the single load point; the filter
  # and page state live in the URL, so a reload or a new node rebuilds the same page.
  #
  # Every store call passes the viewer's scopes and the configured timeout. A failed load
  # sets the error flash and keeps the rows of the last successful one.

  use Phoenix.LiveView

  alias Cupel.Redactor
  alias Cupel.Web.{Format, Load}

  @page_size 50
  # The count stops past this many traces (hardening #11 item 20).
  @count_cap 10_000
  @ranges [
    {"1h", "Last hour", 3_600},
    {"24h", "Last 24 hours", 86_400},
    {"7d", "Last 7 days", 7 * 86_400},
    {"30d", "Last 30 days", 30 * 86_400}
  ]
  @range_keys Enum.map(@ranges, &elem(&1, 0))
  @default_range "24h"
  @q_max 200
  @stale_after 30 * 86_400
  # The params the URL carries, in the order they are written.
  @param_keys ~w(scope model status range q page)

  @no_traces "No traces yet. Cupel records a trace the first time your app calls `Cupel.trace/3` or an instrumented LLM client."
  @no_match "No traces match these filters."
  @stale "No traces in the last 30 days."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Traces",
       cupel_nav: :traces,
       rows: [],
       count: 0,
       page: 1,
       filters: default_filters(),
       empty: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, %{assigns: %{cupel_scopes: []}} = socket) do
    # Let in with no scope: nothing to show, and no store call to make.
    {:noreply, assign(socket, filters: parse(params, []), rows: [], count: 0, empty: :no_scopes)}
  end

  def handle_params(params, _uri, socket) do
    filters = parse(params, socket.assigns.cupel_scopes)
    {:noreply, load(assign(socket, filters: filters), filters)}
  end

  @impl Phoenix.LiveView
  def handle_event("filter", %{"filters" => form}, socket) do
    filters = form |> Map.delete("page") |> parse(socket.assigns.cupel_scopes)
    {:noreply, push_patch(socket, to: url(socket, filters))}
  end

  def handle_event("page", %{"page" => page}, socket) do
    filters = %{socket.assigns.filters | page: parse_page(page)}
    {:noreply, push_patch(socket, to: url(socket, filters))}
  end

  ## Loading

  defp load(socket, filters) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    store = config.dashboard_store
    base = [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
    # The clock is read once per load.
    now = DateTime.utc_now()
    opts = base ++ store_filters(filters, now)

    # The page's rows come first and the count last (hardening #11 item 20), capped at
    # @count_cap so it reads at most that many roots; a count that fails leaves the rows on
    # screen with the error flash and no total.
    with {:ok, roots, socket} <-
           Load.result(socket, store.list_traces(opts ++ page_opts(filters.page))),
         {:ok, totals, socket} <-
           Load.result(socket, store.trace_totals(Enum.map(roots, & &1.trace_id), base)),
         {count, socket} = count(socket, store, opts),
         :ok <- within_last_page(roots, count, filters.page) do
      socket
      |> assign(rows: Enum.map(roots, &row(&1, totals)), count: count, page: filters.page)
      |> assign_empty(roots, store, base, now)
    else
      {:past_end, last} -> push_patch(socket, to: url(socket, %{filters | page: last}))
      {:error, socket} -> socket
    end
  end

  defp count(socket, store, opts) do
    case Load.result(socket, store.count_traces_capped(opts ++ [cap: @count_cap])) do
      {:ok, count, socket} -> {count, socket}
      {:error, socket} -> {nil, socket}
    end
  end

  # An empty page past the first moves to the last page the count knows of.
  defp within_last_page([], count, page) when is_integer(count) and count > 0 do
    last = last_page(count)
    if page > last, do: {:past_end, last}, else: :ok
  end

  defp within_last_page(_roots, _count, _page), do: :ok

  # An empty page asks once, with no filter at all, whether the viewer has any trace, so
  # the message tells "nothing recorded yet" from "nothing matches" from "nothing recent".
  defp assign_empty(socket, [_ | _], _store, _base, _now), do: assign(socket, empty: nil)

  defp assign_empty(socket, [], store, base, now) do
    probe = store.list_traces(base ++ [limit: 1])

    case Load.result(socket, probe, timeout_message: Load.timeout_no_range_message()) do
      {:ok, [], socket} -> assign(socket, empty: :no_traces)
      {:ok, [newest | _], socket} -> assign(socket, empty: empty_for(newest, now))
      {:error, socket} -> assign(socket, empty: nil)
    end
  end

  defp empty_for(newest, now) do
    if DateTime.diff(now, newest.started_at) <= @stale_after,
      do: :no_match,
      else: {:stale, newest.trace_id}
  end

  defp row(root, totals) do
    totals = Map.get(totals, root.trace_id, %{})

    %{
      trace_id: root.trace_id,
      name: root.name,
      models: Enum.join(Map.get(totals, :models, []), ", "),
      error?: Map.get(totals, :error?, root.status == :error),
      tokens: Map.get(totals, :total_tokens, 0),
      cost: Map.get(totals, :cost),
      partial_cost?: Map.get(totals, :cost) != nil and Map.get(totals, :unpriced_calls, 0) > 0,
      duration_us: root.duration_us,
      started_at: root.started_at,
      scope: root.scope
    }
  end

  ## Params

  defp default_filters do
    %{scope: nil, model: nil, status: nil, range: @default_range, q: nil, page: 1}
  end

  # Unknown or malformed values fall back to their defaults. A scope outside the viewer's
  # list is dropped: the store's :scopes restrict the rows anyway.
  defp parse(params, scopes) do
    %{
      scope: parse_scope(params["scope"], scopes),
      model: blank_to_nil(params["model"]),
      status: parse_status(params["status"]),
      range: if(params["range"] in @range_keys, do: params["range"], else: @default_range),
      q: parse_q(params["q"]),
      page: parse_page(params["page"])
    }
  end

  defp parse_scope(scope, scopes) do
    case blank_to_nil(scope) do
      nil -> nil
      scope when scopes == :all -> scope
      scope -> if is_list(scopes) and scope in scopes, do: scope
    end
  end

  defp parse_status("ok"), do: :ok
  defp parse_status("error"), do: :error
  defp parse_status(_), do: nil

  defp parse_q(q) do
    case blank_to_nil(q) do
      nil -> nil
      q -> q |> String.trim() |> String.slice(0, @q_max) |> blank_to_nil()
    end
  end

  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_), do: nil

  defp store_filters(filters, now) do
    {_, _, seconds} = List.keyfind(@ranges, filters.range, 0)

    [
      scope: filters.scope,
      model: filters.model,
      status: filters.status,
      name: filters.q,
      from: DateTime.add(now, -seconds, :second)
    ]
  end

  defp page_opts(page), do: [limit: @page_size, offset: (page - 1) * @page_size]

  defp last_page(count), do: max(div(count + @page_size - 1, @page_size), 1)

  # The URL of `filters`: only the params that differ from their defaults, in a fixed order.
  defp url(socket, filters) do
    query =
      for key <- @param_keys,
          value = url_value(key, filters),
          do: {key, value}

    case query do
      [] -> socket.assigns.cupel_path
      query -> socket.assigns.cupel_path <> "?" <> URI.encode_query(query)
    end
  end

  defp url_value("scope", filters), do: filters.scope
  defp url_value("model", filters), do: filters.model
  defp url_value("status", %{status: nil}), do: nil
  defp url_value("status", filters), do: Atom.to_string(filters.status)
  defp url_value("range", %{range: @default_range}), do: nil
  defp url_value("range", filters), do: filters.range
  defp url_value("q", filters), do: filters.q
  defp url_value("page", %{page: 1}), do: nil
  defp url_value("page", filters), do: Integer.to_string(filters.page)

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns,
        ranges: @ranges,
        no_redactor?: assigns.cupel_config.redactors == [],
        banner: Redactor.no_redactor_warning(),
        first: (assigns.page - 1) * @page_size + 1,
        last_row: (assigns.page - 1) * @page_size + length(assigns.rows),
        total: total_text(assigns.count),
        more?: more?(assigns)
      )

    ~H"""
    <h1 id="cupel-page-title">Traces</h1>

    <div :if={@no_redactor?} id="cupel-redactor-banner" class="cupel-banner" role="note">
      {@banner} Set <code>:redactors</code> in Cupel's configuration to redact it before storage.
    </div>

    <form
      :if={@empty != :no_scopes}
      id="cupel-trace-filters"
      class="cupel-filters"
      phx-change="filter"
      phx-submit="filter"
    >
      <label class="cupel-field">
        <span>Scope</span>
        <select :if={is_list(@cupel_scopes)} id="cupel-filter-scope" name="filters[scope]">
          <option value="">All my scopes</option>
          <option :for={scope <- @cupel_scopes} value={scope} selected={@filters.scope == scope}>
            {scope}
          </option>
        </select>
        <input
          :if={@cupel_scopes == :all}
          id="cupel-filter-scope"
          type="text"
          name="filters[scope]"
          value={@filters.scope}
          placeholder="Any scope"
          phx-debounce="400"
        />
      </label>
      <label class="cupel-field">
        <span>Model</span>
        <input
          id="cupel-filter-model"
          type="text"
          name="filters[model]"
          value={@filters.model}
          placeholder="Exact model name"
          phx-debounce="400"
        />
      </label>
      <label class="cupel-field">
        <span>Status</span>
        <select id="cupel-filter-status" name="filters[status]">
          <option value="" selected={is_nil(@filters.status)}>All</option>
          <option value="ok" selected={@filters.status == :ok}>OK</option>
          <option value="error" selected={@filters.status == :error}>Error</option>
        </select>
      </label>
      <label class="cupel-field">
        <span>Time</span>
        <select id="cupel-filter-range" name="filters[range]">
          <option :for={{key, label, _} <- @ranges} value={key} selected={@filters.range == key}>
            {label}
          </option>
        </select>
      </label>
      <label class="cupel-field cupel-field-wide">
        <span>Name</span>
        <input
          id="cupel-filter-name"
          type="search"
          name="filters[q]"
          value={@filters.q}
          maxlength="200"
          placeholder="Root span name contains"
          phx-debounce="400"
        />
      </label>
    </form>

    <table :if={@rows != []} id="cupel-traces" class="cupel-traces">
      <thead>
        <tr>
          <th scope="col">Name</th>
          <th scope="col">Status</th>
          <th scope="col">Models</th>
          <th scope="col" class="cupel-num">Tokens</th>
          <th scope="col" class="cupel-num">Cost</th>
          <th scope="col" class="cupel-num">Latency</th>
          <th scope="col">Started</th>
          <th scope="col">Scope</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={row <- @rows} id={"trace-#{row.trace_id}"} class="cupel-trace">
          <td class="cupel-cell-name">
            <.link id={"trace-link-#{row.trace_id}"} navigate={Format.trace_path(@cupel_path, row.trace_id)}>
              {row.name}
            </.link>
          </td>
          <td class="cupel-cell-status">
            <span class={["cupel-status", row.error? && "cupel-status-error"]}>
              {Format.status(row.error?)}
            </span>
          </td>
          <td class="cupel-cell-models">{row.models}</td>
          <td class="cupel-cell-tokens cupel-num">{Format.tokens(row.tokens)}</td>
          <td
            class="cupel-cell-cost cupel-num"
            title={row.partial_cost? && "At least this much: some calls have no price"}
          >{Format.cost(row.cost)}{if row.partial_cost?, do: "+"}</td>
          <td class="cupel-cell-latency cupel-num">{Format.duration(row.duration_us)}</td>
          <td class="cupel-cell-started">{Format.timestamp(row.started_at)}</td>
          <td class="cupel-cell-scope">{row.scope}</td>
        </tr>
      </tbody>
    </table>

    <nav :if={@empty != :no_scopes and @rows != []} class="cupel-pager" aria-label="Pages">
      <button
        id="cupel-page-prev"
        type="button"
        phx-click="page"
        phx-value-page={@page - 1}
        disabled={@page <= 1}
      >
        Previous
      </button>
      <span id="cupel-page-info">Showing {@first}-{@last_row}{@total}</span>
      <button
        id="cupel-page-next"
        type="button"
        phx-click="page"
        phx-value-page={@page + 1}
        disabled={not @more?}
      >
        Next
      </button>
    </nav>

    <div :if={@empty} id="cupel-traces-empty" class="cupel-empty">
      <%= case @empty do %>
        <% :no_scopes -> %>
          <p>{no_scopes()}</p>
        <% :no_traces -> %>
          <p>{no_traces()}</p>
        <% :no_match -> %>
          <p>{no_match()}</p>
          <.link id="cupel-clear-filters" patch={@cupel_path <> "?range=30d"}>
            Clear filters and show the last 30 days
          </.link>
        <% {:stale, trace_id} -> %>
          <p>{stale()}</p>
          <.link id="cupel-newest-trace" navigate={Format.trace_path(@cupel_path, trace_id)}>
            Open the newest trace
          </.link>
      <% end %>
    </div>
    """
  end

  # " of <n>", " of more than 10,000" past the cap, or nothing when the count failed.
  defp total_text(count) when is_integer(count) and count > @count_cap,
    do: " of more than #{Format.tokens(@count_cap)}"

  defp total_text(count) when is_integer(count), do: " of #{count}"
  defp total_text(_count), do: ""

  # A later page exists when the known count says so; past the cap, or with no count, when
  # this page is full.
  defp more?(%{count: count, page: page}) when is_integer(count) and count <= @count_cap,
    do: page < last_page(count)

  defp more?(%{rows: rows}), do: length(rows) == @page_size

  defp no_scopes, do: Load.no_scopes_message()
  defp no_traces, do: @no_traces
  defp no_match, do: @no_match
  defp stale, do: @stale
end
