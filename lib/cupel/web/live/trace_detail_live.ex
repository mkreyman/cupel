defmodule Cupel.Web.TraceDetailLive do
  @moduledoc false

  # One trace at <path>/traces/:trace_id: its spans as a tree and a panel for the selected
  # span (US-1.12). The spans are read once per trace_id, through the dashboard store with
  # the viewer's scopes and the configured timeout, and kept in assigns; the selection is
  # the `span` URL param, so selecting a span never re-queries and a reload rebuilds the
  # same view.
  #
  # A trace the viewer cannot see renders exactly like one that never existed or was
  # pruned, so the page never reveals that a trace exists in another scope. A failed read
  # shows the error flash and a way back, never the empty state: the trace may well exist.

  use Phoenix.LiveView

  alias Cupel.Web.{Format, Load, SpanContent}
  alias Phoenix.LiveView.JS

  @not_found "This trace has no spans, or they were pruned."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Trace",
       cupel_nav: :traces,
       trace_id: nil,
       state: :loading,
       spans: %{},
       order: [],
       tree: [],
       truncated: false,
       selected: nil,
       panel: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"trace_id" => trace_id} = params, _uri, socket) do
    socket =
      if socket.assigns.trace_id == trace_id and socket.assigns.state == :ok,
        do: socket,
        else: load(assign(socket, trace_id: trace_id), trace_id)

    {:noreply, select(socket, params["span"])}
  end

  @impl Phoenix.LiveView
  def handle_event("select", %{"span" => span_id}, socket) do
    {:noreply, push_patch(socket, to: span_path(socket, span_id))}
  end

  ## Loading

  # A viewer with no scope sees nothing, so its page is the not-found page, with no read.
  defp load(%{assigns: %{cupel_scopes: []}} = socket, _trace_id), do: not_found(socket)

  defp load(socket, trace_id) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    opts = [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]

    case config.dashboard_store.get_trace(trace_id, opts) do
      {:error, :not_found} ->
        socket |> clear_flash(:error) |> not_found()

      result ->
        case Load.result(socket, result, timeout_message: Load.timeout_no_range_message()) do
          {:ok, %{spans: spans, truncated: truncated}, socket} ->
            loaded(socket, spans, truncated)

          {:error, socket} ->
            assign(socket, state: :error, spans: %{}, tree: [], truncated: false)
        end
    end
  end

  defp not_found(socket),
    do: assign(socket, state: :not_found, spans: %{}, tree: [], truncated: false)

  defp loaded(socket, [], _truncated), do: not_found(socket)

  defp loaded(socket, spans, truncated) do
    assign(socket,
      state: :ok,
      spans: Map.new(spans, &{&1.span_id, &1}),
      order: Enum.map(spans, & &1.span_id),
      tree: tree(spans),
      truncated: truncated,
      page_title: root_span(spans).name
    )
  end

  # Spans arrive in start order. A span is a top-level node when it has no parent or its
  # parent is not among the spans; siblings keep start order. A span left unvisited (a
  # parent cycle in bad data) is shown at the top level too, so no span is ever hidden.
  defp tree(spans) do
    ids = MapSet.new(spans, & &1.span_id)
    children = Enum.group_by(spans, & &1.parent_span_id)

    {nodes, visited} = build(roots(spans, ids), children, MapSet.new())

    # build/3 skips a span already placed, so each leftover lands once.
    {rest, _visited} =
      Enum.reduce(spans, {[], visited}, fn span, {acc, visited} ->
        {placed, visited} = build([span], children, visited)
        {Enum.reverse(placed, acc), visited}
      end)

    nodes ++ Enum.reverse(rest)
  end

  defp build(spans, children, visited) do
    {nodes, visited} =
      Enum.reduce(spans, {[], visited}, fn span, {acc, visited} ->
        if MapSet.member?(visited, span.span_id) do
          {acc, visited}
        else
          visited = MapSet.put(visited, span.span_id)
          {kids, visited} = build(Map.get(children, span.span_id, []), children, visited)
          {[%{span: summary(span), children: kids} | acc], visited}
        end
      end)

    {Enum.reverse(nodes), visited}
  end

  defp roots(spans, ids) do
    Enum.filter(spans, &(is_nil(&1.parent_span_id) or not MapSet.member?(ids, &1.parent_span_id)))
  end

  # The earliest top-level span; with none (every span in a parent cycle), the earliest.
  defp root_span([first | _] = spans) do
    case roots(spans, MapSet.new(spans, & &1.span_id)) do
      [root | _] -> root
      [] -> first
    end
  end

  defp summary(span) do
    %{
      id: span.span_id,
      name: span.name,
      kind: kind(span.kind),
      duration: Format.duration(span.duration_us),
      error?: span.status == :error
    }
  end

  ## Selection

  defp select(%{assigns: %{state: :ok}} = socket, span_id) do
    %{spans: spans, order: order} = socket.assigns

    id =
      if is_binary(span_id) and Map.has_key?(spans, span_id),
        do: span_id,
        else: default_span(order, spans)

    assign(socket, selected: id, panel: panel(Map.fetch!(spans, id)))
  end

  defp select(socket, _span_id), do: assign(socket, selected: nil, panel: nil)

  # The earliest span that errored, else the root (the earliest top-level span).
  defp default_span(order, spans) do
    Enum.find(order, &(spans[&1].status == :error)) ||
      order |> Enum.map(&spans[&1]) |> root_span() |> Map.fetch!(:span_id)
  end

  defp panel(span) do
    {input_label, output_label} =
      if span.kind == :tool, do: {"Arguments", "Result"}, else: {"Input", "Output"}

    %{
      id: span.span_id,
      name: span.name,
      kind: kind(span.kind),
      model: span.model,
      provider: span.provider,
      error?: span.status == :error,
      input_tokens: Format.tokens(span.input_tokens),
      output_tokens: Format.tokens(span.output_tokens),
      cost: Format.cost(span.cost),
      duration: Format.duration(span.duration_us),
      error: if(span.status == :error, do: SpanContent.build(span.error)),
      fields: [
        {"input", input_label, SpanContent.build(span.input)},
        {"output", output_label, SpanContent.build(span.output)}
      ]
    }
  end

  defp kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp kind(kind), do: to_string(kind)

  defp span_path(socket, span_id),
    do:
      trace_path(socket.assigns.cupel_path, socket.assigns.trace_id) <>
        "?" <> URI.encode_query(span: span_id)

  defp trace_path(base, trace_id),
    do:
      String.trim_trailing(base, "/") <>
        "/traces/" <> URI.encode(trace_id, &URI.char_unreserved?/1)

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <h1 id="cupel-page-title">Trace</h1>

    <p>
      <.link id="cupel-back" navigate={@cupel_path} class="cupel-back">Back to traces</.link>
    </p>

    <div :if={@state == :not_found} id="cupel-trace-empty" class="cupel-empty">
      <p>{not_found_message()}</p>
    </div>

    <div :if={@state == :ok} class="cupel-trace-detail">
      <section class="cupel-span-tree" aria-label="Spans">
        <p :if={@truncated} id="cupel-trace-truncated" class="cupel-note">
          This trace has more spans than Cupel shows at once; these are the earliest.
        </p>
        <ul class="cupel-tree" role="tree">
          <.span_node :for={node <- @tree} node={node} selected={@selected} />
        </ul>
      </section>

      <section id="cupel-span-panel" class="cupel-span-panel" aria-label="Selected span">
        <h2 id="span-name">{@panel.name}</h2>
        <dl class="cupel-span-fields">
          <dt>Kind</dt>
          <dd id="span-kind">{@panel.kind}</dd>
          <dt>Status</dt>
          <dd id="span-status">
            <span class={["cupel-status", @panel.error? && "cupel-status-error"]}>
              {Format.status(@panel.error?)}
            </span>
          </dd>
          <dt>Model</dt>
          <dd id="span-model">{@panel.model}</dd>
          <dt>Provider</dt>
          <dd id="span-provider">{@panel.provider}</dd>
          <dt>Input tokens</dt>
          <dd id="span-input-tokens">{@panel.input_tokens}</dd>
          <dt>Output tokens</dt>
          <dd id="span-output-tokens">{@panel.output_tokens}</dd>
          <dt>Cost</dt>
          <dd id="span-cost">{@panel.cost}</dd>
          <dt>Duration</dt>
          <dd id="span-duration">{@panel.duration}</dd>
        </dl>

        <div :if={@panel.error} class="cupel-span-error-block">
          <h3>Error</h3>
          <pre id="span-error" class="cupel-pre cupel-pre-error">{error_text(@panel.error)}</pre>
          <.truncated field="error" note={@panel.error.note} />
        </div>

        <div :for={{field, label, content} <- @panel.fields} :if={content} class="cupel-span-content">
          <h3>{label}</h3>
          <%= for {block, n} <- Enum.with_index(content.blocks) do %>
            <%= case block do %>
              <% {:message, role, pieces} -> %>
                <div id={"span-#{field}-message-#{n}"} class="cupel-message">
                  <div class="cupel-message-role">{role}</div>
                  <%= for piece <- pieces do %>
                    <%= case piece do %>
                      <% {:text, text} -> %>
                        <div class="cupel-message-text">{text}</div>
                      <% {:json, json} -> %>
                        <pre class="cupel-pre">{json}</pre>
                    <% end %>
                  <% end %>
                </div>
              <% {:pre, text} -> %>
                <pre id={"span-#{field}-value"} class="cupel-pre">{text}</pre>
            <% end %>
          <% end %>
          <.truncated field={field} note={content.note} />
        </div>
      </section>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :selected, :string, default: nil

  defp span_node(assigns) do
    ~H"""
    <li id={"span-#{@node.span.id}"} class="cupel-span-node" role="treeitem">
      <div class="cupel-span-row">
        <button
          :if={@node.children != []}
          id={"span-toggle-#{@node.span.id}"}
          type="button"
          class="cupel-span-toggle"
          aria-expanded="true"
          aria-controls={"span-children-#{@node.span.id}"}
          aria-label={"Show or hide the children of #{@node.span.name}"}
          phx-click={toggle(@node.span.id)}
        >
          <span aria-hidden="true">▾</span>
        </button>
        <span :if={@node.children == []} class="cupel-span-toggle-spacer" aria-hidden="true"></span>
        <button
          id={"span-select-#{@node.span.id}"}
          type="button"
          class={["cupel-span-select", @selected == @node.span.id && "cupel-span-selected"]}
          aria-current={if @selected == @node.span.id, do: "true"}
          phx-click={
            JS.push("select", value: %{span: @node.span.id})
            |> JS.dispatch("cupel:scroll-to", to: "#cupel-span-panel")
          }
        >
          <span class="cupel-span-name">{@node.span.name}</span>
          <span class="cupel-span-kind">{@node.span.kind}</span>
          <span class="cupel-span-duration">{@node.span.duration}</span>
          <span :if={@node.span.error?} class="cupel-status cupel-status-error">Error</span>
        </button>
      </div>
      <ul
        :if={@node.children != []}
        id={"span-children-#{@node.span.id}"}
        class="cupel-tree-children"
        role="group"
      >
        <.span_node :for={child <- @node.children} node={child} selected={@selected} />
      </ul>
    </li>
    """
  end

  attr :field, :string, required: true
  attr :note, :map, default: nil

  defp truncated(assigns) do
    ~H"""
    <p :if={@note} id={"span-truncated-#{@field}"} class="cupel-note">
      Showing the first {@note.shown_kb} KB of {@note.total_kb} KB.
    </p>
    """
  end

  # Hides and shows the children on the client only.
  defp toggle(id) do
    JS.toggle(to: "#span-children-#{id}")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#span-toggle-#{id}")
  end

  defp error_text(%{blocks: blocks}) do
    Enum.map_join(blocks, "\n", fn
      {:pre, text} -> text
      {:message, _role, pieces} -> Enum.map_join(pieces, "\n", &elem(&1, 1))
    end)
  end

  defp not_found_message, do: @not_found
end
