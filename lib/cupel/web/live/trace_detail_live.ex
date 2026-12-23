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

  #
  # "Add to dataset" (US-1.16) copies the span the panel shows into a dataset of that
  # span's effective scope. The scope is read from the loaded trace, never from the form;
  # Cupel.Datasets checks it again against the stored span and dataset.

  use Phoenix.LiveView

  import Cupel.Web.AddToDataset, only: [add_to_dataset: 1]

  alias Cupel.Datasets
  alias Cupel.Web.{AddToDataset, Auth, Format, Load, SpanContent}
  alias Phoenix.LiveView.JS

  @not_found "This trace has no spans, or they were pruned."
  @form_size 50
  @blank_name "Enter a name."
  @bad_name "Cupel cannot store this name. Use at most 200 characters and 800 bytes of text."
  @span_gone "This span is no longer stored, so it cannot be added."
  @content_gone "This span is no longer stored, so its content is gone."
  @trace_changed "This span's trace changed since the page loaded. Reload the trace and try again."
  @dataset_gone "That dataset no longer exists. Choose another one."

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
       panel: nil,
       add_form: nil,
       added: nil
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

  # A viewer the resolver lets read but not edit gets no Add to dataset; an event sent
  # anyway is refused before any query (hardening #11 item 22).
  def handle_event(event, _params, %{assigns: %{cupel_can_edit: false}} = socket)
      when event in ["add-to-dataset", "add-to-dataset-change", "add-to-dataset-submit"],
      do: {:noreply, put_flash(socket, :error, Auth.read_only_message())}

  # With no span on screen there is nothing to add.
  def handle_event(event, _params, %{assigns: %{selected: nil}} = socket)
      when event in ["add-to-dataset", "add-to-dataset-change", "add-to-dataset-submit"],
      do: {:noreply, socket}

  def handle_event("add-to-dataset", _params, %{assigns: %{add_form: nil}} = socket) do
    {:noreply, open_form(socket)}
  end

  def handle_event("add-to-dataset", _params, socket) do
    {:noreply, assign(socket, add_form: nil)}
  end

  def handle_event("add-to-dataset-change", %{"add" => params}, socket) do
    case socket.assigns.add_form do
      nil ->
        {:noreply, socket}

      form ->
        choice = to_string(params["dataset"] || form.choice)
        name = to_string(params["name"] || form.name)
        error = if choice == form.choice, do: form.error
        {:noreply, assign(socket, add_form: %{form | choice: choice, name: name, error: error})}
    end
  end

  def handle_event("add-to-dataset-submit", %{"add" => params}, socket) do
    case socket.assigns.add_form do
      nil -> {:noreply, socket}
      form -> {:noreply, submit(socket, form, params)}
    end
  end

  ## Loading

  # A viewer with no scope sees nothing, so its page is the not-found page, with no read.
  defp load(%{assigns: %{cupel_scopes: []}} = socket, _trace_id), do: not_found(socket)

  # The tree reads only summary columns (content: false); the selected span's content is
  # read on its own in select/2 (hardening #11 item 18), so assigns never hold up to 2,000
  # spans' input, output, error and attributes.
  defp load(socket, trace_id) do
    case socket.assigns.cupel_config.dashboard_store.get_trace(
           trace_id,
           read_opts(socket) ++ [content: false]
         ) do
      {:error, :not_found} ->
        socket |> clear_flash(:error) |> not_found()

      result ->
        case Load.result(socket, result, timeout_message: Load.timeout_no_range_message()) do
          {:ok, %{spans: spans, truncated: truncated}, socket} ->
            loaded(socket, spans, truncated)

          {:error, socket} ->
            assign(socket, state: :error, spans: %{}, tree: [], truncated: false, panel: nil)
        end
    end
  end

  defp not_found(socket),
    do: assign(socket, state: :not_found, spans: %{}, tree: [], truncated: false, panel: nil)

  defp loaded(socket, [], _truncated), do: not_found(socket)

  defp loaded(socket, spans, truncated) do
    assign(socket,
      state: :ok,
      spans: Map.new(spans, &{&1.span_id, &1}),
      order: Enum.map(spans, & &1.span_id),
      tree: tree(spans),
      truncated: truncated,
      panel: nil,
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

    if id == socket.assigns.selected and socket.assigns.panel != nil do
      socket
    else
      socket
      |> assign(selected: id, add_form: nil, added: nil)
      |> assign_panel(Map.fetch!(spans, id))
    end
  end

  defp select(socket, _span_id),
    do: assign(socket, selected: nil, panel: nil, add_form: nil, added: nil)

  # The earliest span that errored, else the root (the earliest top-level span).
  defp default_span(order, spans) do
    Enum.find(order, &(spans[&1].status == :error)) ||
      order |> Enum.map(&spans[&1]) |> root_span() |> Map.fetch!(:span_id)
  end

  # The panel of `summary` (a span of the tree), with its content read on its own. A span
  # pruned since the page loaded keeps its summary and says its content is gone; a failed
  # read keeps the summary and shows the error flash.
  defp assign_panel(socket, summary) do
    store = socket.assigns.cupel_config.dashboard_store

    case store.get_span(socket.assigns.trace_id, summary.span_id, read_opts(socket)) do
      {:error, :not_found} ->
        assign(socket, panel: Map.put(panel(summary, false), :gone?, true))

      result ->
        case Load.result(socket, result, timeout_message: Load.timeout_no_range_message()) do
          {:ok, span, socket} -> assign(socket, panel: panel(span, true))
          {:error, socket} -> assign(socket, panel: panel(summary, false))
        end
    end
  end

  defp panel(span, content?) do
    {input_label, output_label} =
      if span.kind == :tool, do: {"Arguments", "Result"}, else: {"Input", "Output"}

    %{
      gone?: false,
      id: span.span_id,
      name: span.name,
      kind: kind(span.kind),
      model: span.model,
      provider: span.provider,
      error?: span.status == :error,
      input_tokens: Format.tokens(span.input_tokens),
      output_tokens: Format.tokens(span.output_tokens),
      cache_read_tokens: Format.tokens(span.cache_read_tokens),
      cache_write_tokens: Format.tokens(span.cache_write_tokens),
      cost: Format.cost(span.cost),
      duration: Format.duration(span.duration_us),
      error: if(content? and span.status == :error, do: SpanContent.build(span.error)),
      fields:
        if(content?,
          do: [
            {"input", input_label, SpanContent.build(span.input)},
            {"output", output_label, SpanContent.build(span.output)}
          ],
          else: []
        )
    }
  end

  ## Add to dataset

  # The span's effective scope (US-1.3 AC-1.3.7): its own, or the trace root's when its own
  # is nil. The root is the earliest span with no parent, as Cupel.Store and
  # Cupel.Datasets find it; the spans are in start order.
  defp effective_scope(%{assigns: %{spans: spans, order: order, selected: id}}) do
    case spans[id].scope do
      nil ->
        root = Enum.find_value(order, &if(is_nil(spans[&1].parent_span_id), do: spans[&1]))
        root && root.scope

      scope ->
        scope
    end
  end

  defp read_opts(socket) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
  end

  # The copy goes to the instance's own repo, never a mount's read replica (hardening #11
  # item 21); it reads the span there too, so a replica's lag cannot lose it.
  defp write_opts(socket),
    do: Keyword.put(read_opts(socket), :config, socket.assigns.cupel_write_config)

  defp dataset_result(socket, result),
    do: Load.result(socket, result, timeout_message: Load.timeout_no_range_message())

  # The 50 newest datasets of the span's scope; the viewer's scopes still apply, so the
  # filter only narrows. A failed read leaves the form closed with the error flash.
  defp open_form(socket) do
    case list_form_datasets(socket) do
      {:ok, datasets, socket} ->
        choice =
          if datasets == [], do: AddToDataset.new_choice(), else: to_string(hd(datasets).id)

        assign(socket, add_form: %{datasets: datasets, choice: choice, name: "", error: nil})

      {:error, socket} ->
        socket
    end
  end

  defp list_form_datasets(socket) do
    opts = read_opts(socket) ++ [scope: effective_scope(socket), limit: @form_size]

    case dataset_result(socket, Datasets.list_datasets(opts)) do
      {:ok, datasets, socket} ->
        {:ok, Enum.map(datasets, &%{id: &1.id, name: &1.name}), socket}

      {:error, socket} ->
        {:error, socket}
    end
  end

  defp submit(socket, form, params) do
    choice = to_string(params["dataset"] || form.choice)
    name = to_string(params["name"] || "")
    form = %{form | choice: choice, name: name, error: nil}
    socket = assign(socket, add_form: form)

    if choice == AddToDataset.new_choice(),
      do: submit_new(socket, String.trim(name)),
      else: submit_existing(socket, form, choice)
  end

  # Only a dataset the form offered: any other id (deleted since, another scope, forged)
  # is refused before a call.
  defp submit_existing(socket, form, choice) do
    case Enum.find(form.datasets, &(to_string(&1.id) == choice)) do
      nil -> dataset_gone(socket, choice)
      dataset -> copy(socket, dataset, false)
    end
  end

  defp submit_new(socket, "") do
    socket |> clear_flash(:info) |> field_error(@blank_name)
  end

  # A name already taken in the scope resolves to that dataset, so a double submit or a
  # name typed for a dataset beyond the 50 listed adds to the one dataset. The dataset is
  # created and the span copied in one transaction (G16): a copy that fails (the span or its
  # root pruned since the page loaded) leaves no empty new dataset.
  defp submit_new(socket, name) do
    %{trace_id: trace_id, selected: span_id} = socket.assigns
    scope = effective_scope(socket)

    case Datasets.copy_span_to_named_dataset(scope, name, trace_id, span_id, write_opts(socket)) do
      {:ok, dataset, _example, outcome} ->
        added(socket, %{id: dataset.id, name: dataset.name}, outcome, true)

      {:error, %Ecto.Changeset{}} ->
        socket |> clear_flash(:info) |> field_error(@bad_name)

      error ->
        copy_failed(socket, error, nil)
    end
  end

  defp copy(socket, dataset, new?) do
    %{trace_id: trace_id, selected: span_id} = socket.assigns

    case Datasets.copy_span_to_dataset(dataset.id, trace_id, span_id, write_opts(socket)) do
      {:ok, _example, outcome} -> added(socket, dataset, outcome, new?)
      error -> copy_failed(socket, error, to_string(dataset.id))
    end
  end

  defp added(socket, dataset, outcome, new?) do
    verb = if outcome == :created, do: "Added to", else: "Already in"

    socket
    |> clear_flash(:error)
    |> put_flash(:info, "#{verb} #{dataset.name}.")
    |> assign(added: dataset)
    |> offer(dataset, new?)
  end

  defp copy_failed(socket, {:error, :span_not_found}, _id), do: flash_error(socket, @span_gone)

  defp copy_failed(socket, {:error, :scope_mismatch}, _id),
    do: flash_error(socket, @trace_changed)

  defp copy_failed(socket, {:error, :not_found}, id), do: dataset_gone(socket, id)
  defp copy_failed(socket, error, _id), do: failed(socket, error)

  # A dataset reached by name becomes the form's choice, listed first if it was not.
  defp offer(socket, _dataset, false), do: socket

  defp offer(%{assigns: %{add_form: form}} = socket, dataset, true) do
    datasets =
      if Enum.any?(form.datasets, &(&1.id == dataset.id)),
        do: form.datasets,
        else: [dataset | form.datasets]

    choice = to_string(dataset.id)
    assign(socket, add_form: %{form | datasets: datasets, choice: choice, name: ""})
  end

  defp dataset_gone(%{assigns: %{add_form: form}} = socket, id) do
    datasets = Enum.reject(form.datasets, &(to_string(&1.id) == id))

    choice =
      case datasets do
        [] -> AddToDataset.new_choice()
        [first | _] -> if form.choice == id, do: to_string(first.id), else: form.choice
      end

    socket
    |> flash_error(@dataset_gone)
    |> assign(add_form: %{form | datasets: datasets, choice: choice})
  end

  defp field_error(%{assigns: %{add_form: form}} = socket, message),
    do: assign(socket, add_form: %{form | error: message})

  defp flash_error(socket, message),
    do: socket |> clear_flash(:info) |> put_flash(:error, message)

  defp failed(socket, error) do
    {:error, socket} = dataset_result(clear_flash(socket, :info), error)
    socket
  end

  defp kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp kind(kind), do: to_string(kind)

  defp span_path(socket, span_id),
    do:
      Format.trace_path(socket.assigns.cupel_path, socket.assigns.trace_id) <>
        "?" <> URI.encode_query(span: span_id)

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
          <dt :if={@panel.cache_read_tokens != ""}>Cache read tokens</dt>
          <dd :if={@panel.cache_read_tokens != ""} id="span-cache-read-tokens">{@panel.cache_read_tokens}</dd>
          <dt :if={@panel.cache_write_tokens != ""}>Cache write tokens</dt>
          <dd :if={@panel.cache_write_tokens != ""} id="span-cache-write-tokens">{@panel.cache_write_tokens}</dd>
          <dt>Cost</dt>
          <dd id="span-cost">{@panel.cost}</dd>
          <dt>Duration</dt>
          <dd id="span-duration">{@panel.duration}</dd>
        </dl>

        <.add_to_dataset
          :if={@cupel_can_edit}
          form={@add_form}
          added={@added}
          cupel_path={@cupel_path}
        />
        <p :if={!@cupel_can_edit} id="read-only-note" class="cupel-muted">
          {read_only_message()}
        </p>

        <p :if={@panel.gone?} id="span-gone" class="cupel-note">{span_gone_message()}</p>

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
      <%= case @note do %>
        <% %{size_kb: size_kb} -> %>
          Cupel stored only the size of this value: {size_kb} KB.
        <% %{shown_kb: shown_kb, total_kb: total_kb} -> %>
          Showing the first {shown_kb} KB of {total_kb} KB.
      <% end %>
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
  defp read_only_message, do: Auth.read_only_message()

  defp span_gone_message, do: @content_gone
end
