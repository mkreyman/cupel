defmodule Cupel.Web.DatasetLive do
  @moduledoc false

  # One dataset at <path>/datasets/:id: its examples oldest first, 50 a page, a delete on
  # each row, and "Run experiment", which shows the eval line and the command to run it
  # (US-1.16). The page lives in the URL; the dataset is read once per id and the page of
  # examples on every handle_params/3, so a reload or another node rebuilds the same view.
  #
  # A dataset the viewer cannot see renders exactly like one that does not exist. A failed
  # read sets the error flash and keeps the rows of the last successful one; a failed first
  # read shows only the flash, never the empty or not-found state.

  use Phoenix.LiveView

  alias Cupel.{Datasets, Example}
  alias Cupel.Web.{Auth, Format, Load}

  @page_size 50
  @cut 200
  @no_examples ~s(This dataset has no examples yet. Add one from a span with "Add to dataset" on a trace.)
  @not_found "This dataset does not exist, or it is outside the scopes you can see."
  @confirm "Delete this example? Its results in past experiments are deleted too."
  @already_deleted "That example was already deleted."
  @copied "Copied"
  @copy_failed "Copy failed. Select the text and copy it by hand."
  @command "mix cupel.eval MyApp.SomeEval"

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Dataset",
       cupel_nav: :datasets,
       id: nil,
       dataset: nil,
       state: :loading,
       rows: nil,
       count: 0,
       page: 1,
       run_panel?: false
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket =
      if socket.assigns.id == id,
        do: socket,
        else: assign(socket, id: id, dataset: nil, rows: nil)

    {:noreply, load(socket, parse_page(params["page"]))}
  end

  @impl Phoenix.LiveView
  def handle_event("page", %{"page" => page}, socket) do
    {:noreply, push_patch(socket, to: url(socket, parse_page(page)))}
  end

  # A viewer the resolver lets read but not edit sees no Delete; an event sent anyway is
  # refused before any query (hardening #11 item 22).
  def handle_event("delete-example", _params, %{assigns: %{cupel_can_edit: false}} = socket),
    do: {:noreply, put_flash(socket, :error, Auth.read_only_message())}

  # Only a loaded dataset has rows to delete.
  def handle_event("delete-example", _params, %{assigns: %{dataset: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("delete-example", %{"id" => id}, socket) do
    case Datasets.delete_example(parse_id(id), write_opts(socket)) do
      {:error, :not_found} ->
        socket = put_flash(socket, :info, @already_deleted)
        {:noreply, load(socket, socket.assigns.page)}

      result ->
        case result(socket, result) do
          {:ok, _example, socket} ->
            {:noreply, socket |> clear_flash(:info) |> load(socket.assigns.page)}

          {:error, socket} ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("run-experiment", _params, socket) do
    {:noreply, assign(socket, run_panel?: not socket.assigns.run_panel?)}
  end

  ## Loading

  # Every load reads the dataset first, so one deleted (or moved out of the viewer's
  # scopes) since the page opened shows the not-found state, never an empty one. A viewer
  # with no scope sees no dataset, so its page is the not-found page, with no read.
  defp load(%{assigns: %{cupel_scopes: []}} = socket, _page), do: not_found(socket)

  defp load(socket, page) do
    case Datasets.get_dataset(parse_id(socket.assigns.id), opts(socket)) do
      {:error, :not_found} ->
        socket |> clear_flash(:error) |> not_found()

      result ->
        case result(socket, result) do
          {:ok, dataset, socket} ->
            socket
            |> assign(dataset: dataset, page_title: dataset.name)
            |> load_page(page)

          # The first load keeps nothing to show; a later one keeps its rows.
          {:error, %{assigns: %{rows: nil}} = socket} ->
            assign(socket, state: :error)

          {:error, socket} ->
            socket
        end
    end
  end

  defp not_found(socket),
    do: assign(socket, state: :not_found, dataset: nil, rows: nil, run_panel?: false)

  # The page first, then the count: an empty page past the first asks the count whether to
  # move to the last page. On an error the rows of the last load stay.
  defp load_page(socket, page) do
    id = socket.assigns.dataset.id
    opts = opts(socket)
    page_opts = [limit: @page_size, offset: (page - 1) * @page_size]

    with {:ok, examples, socket} <- result(socket, Datasets.list_examples(id, opts ++ page_opts)),
         {:ok, count, socket} <- result(socket, Datasets.count_examples(id, opts)),
         :ok <- within_last_page(examples, count, page) do
      assign(socket,
        state: :ok,
        rows: Enum.map(examples, &row/1),
        count: count,
        page: page
      )
    else
      {:past_end, last} -> push_patch(socket, to: url(socket, last))
      {:error, socket} -> socket
    end
  end

  defp opts(socket) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
  end

  # The delete goes to the instance's own repo, never a mount's read replica.
  defp write_opts(socket),
    do: Keyword.put(opts(socket), :config, socket.assigns.cupel_write_config)

  defp result(socket, result),
    do: Load.result(socket, result, timeout_message: Load.timeout_no_range_message())

  defp within_last_page([], count, page) when count > 0 and page > 1,
    do: {:past_end, last_page(count)}

  defp within_last_page(_examples, _count, _page), do: :ok

  defp row(example) do
    %{
      id: example.id,
      input: cell(example.input),
      expected: cell(example.expected),
      source: if(example.source_trace_id, do: {example.source_trace_id, example.source_span_id})
    }
  end

  # The value as compact JSON, cut to 200 characters; rendered as text, never as HTML.
  defp cell(value) do
    text =
      case Jason.encode(Example.unwrap(value || %{})) do
        {:ok, json} -> json
        {:error, _} -> inspect(value)
      end

    if String.length(text) > @cut, do: String.slice(text, 0, @cut) <> "…", else: text
  end

  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  # An id that is not a positive integer names no row; Cupel.Datasets answers it without
  # a query.
  defp parse_id(id) when is_integer(id), do: id

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_id(_), do: nil

  defp last_page(count), do: max(div(count + @page_size - 1, @page_size), 1)

  defp url(socket, 1),
    do: Format.dataset_path(socket.assigns.cupel_path, socket.assigns.dataset.id)

  defp url(socket, page), do: url(socket, 1) <> "?" <> URI.encode_query(page: page)

  defp source_path(base, {trace_id, nil}), do: Format.trace_path(base, trace_id)

  defp source_path(base, {trace_id, span_id}),
    do: Format.trace_path(base, trace_id) <> "?" <> URI.encode_query(span: span_id)

  # The line a host eval module declares over `dataset` (README Names: evals).
  defp dataset_line(%{scope: nil, name: name}),
    do: "use Cupel.Eval, dataset: #{inspect(name)}, scorers: [Cupel.Scorers.ExactMatch]"

  defp dataset_line(%{scope: scope, name: name}),
    do:
      "use Cupel.Eval, dataset: {#{inspect(scope)}, #{inspect(name)}}, scorers: [Cupel.Scorers.ExactMatch]"

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns,
        first: (assigns.page - 1) * @page_size + 1,
        last_row: (assigns.page - 1) * @page_size + length(assigns.rows || []),
        last_page: last_page(assigns.count),
        confirm: @confirm,
        read_only: Auth.read_only_message(),
        command: @command,
        copied: @copied,
        copy_failed: @copy_failed
      )

    ~H"""
    <p>
      <.link
        id="cupel-back"
        navigate={String.trim_trailing(@cupel_path, "/") <> "/datasets"}
        class="cupel-back"
      >
        Back to datasets
      </.link>
    </p>

    <h1 :if={!(@dataset && @rows)} id="cupel-page-title">Dataset</h1>

    <div :if={@state == :not_found} id="dataset-not-found" class="cupel-empty">
      <p>{not_found()}</p>
    </div>

    <div :if={@dataset && @rows} id="dataset" class="cupel-dataset-page">
      <div class="cupel-page-head">
        <div class="cupel-page-head-text">
          <h1 id="cupel-page-title">{@dataset.name}</h1>
          <p :if={@dataset.description} id="dataset-description" class="cupel-muted">
            {@dataset.description}
          </p>
          <dl class="cupel-facts">
            <dt>Scope</dt>
            <dd id="dataset-scope">{@dataset.scope || "none"}</dd>
            <dt>Examples</dt>
            <dd id="dataset-example-count">{@count}</dd>
          </dl>
        </div>
        <button
          id="run-experiment"
          type="button"
          class="cupel-button cupel-button-primary"
          phx-click="run-experiment"
          aria-expanded={to_string(@run_panel?)}
          aria-controls="run-experiment-panel"
        >
          Run experiment
        </button>
      </div>

      <p :if={!@cupel_can_edit} id="read-only-note" class="cupel-muted">{@read_only}</p>

      <section
        :if={@run_panel?}
        id="run-experiment-panel"
        class="cupel-panel"
        aria-label="Run experiment"
      >
        <p>Declare an eval module over this dataset:</p>
        <div class="cupel-copy-row">
          <pre id="run-experiment-dataset-line" class="cupel-pre">{dataset_line(@dataset)}</pre>
          <button
            id="copy-dataset-line"
            type="button"
            class="cupel-button"
            phx-hook="CupelCopy"
            data-copy={dataset_line(@dataset)}
            data-copied={@copied}
            data-copy-failed={@copy_failed}
            aria-live="polite"
          >
            Copy
          </button>
        </div>
        <p>Then run it from the host app:</p>
        <div class="cupel-copy-row">
          <pre id="run-experiment-command" class="cupel-pre">{@command}</pre>
          <button
            id="copy-command"
            type="button"
            class="cupel-button"
            phx-hook="CupelCopy"
            data-copy={@command}
            data-copied={@copied}
            data-copy-failed={@copy_failed}
            aria-live="polite"
          >
            Copy
          </button>
        </div>
      </section>

      <table :if={@rows != []} id="examples" class="cupel-table">
        <thead>
          <tr>
            <th scope="col">Input</th>
            <th scope="col">Expected</th>
            <th scope="col">Source</th>
            <th :if={@cupel_can_edit} scope="col"><span class="cupel-sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={"example-#{row.id}"} class="cupel-row cupel-example">
            <td class="cupel-cell-input" data-label="Input"><code>{row.input}</code></td>
            <td class="cupel-cell-expected" data-label="Expected"><code>{row.expected}</code></td>
            <td class={["cupel-cell-source", !row.source && "cupel-cell-blank"]} data-label="Source">
              <.link :if={row.source} navigate={source_path(@cupel_path, row.source)}>
                From trace
              </.link>
            </td>
            <td :if={@cupel_can_edit} class="cupel-cell-actions">
              <button
                id={"delete-example-#{row.id}"}
                type="button"
                class="cupel-button cupel-button-danger"
                phx-click="delete-example"
                phx-value-id={row.id}
                data-confirm={@confirm}
              >
                Delete
              </button>
            </td>
          </tr>
        </tbody>
      </table>

      <nav :if={@count > 0} class="cupel-pager" aria-label="Pages">
        <button
          id="examples-prev"
          type="button"
          phx-click="page"
          phx-value-page={@page - 1}
          disabled={@page <= 1}
        >
          Previous
        </button>
        <span id="examples-page-info" class="cupel-page-info">
          Showing {@first}-{@last_row} of {@count}
        </span>
        <button
          id="examples-next"
          type="button"
          phx-click="page"
          phx-value-page={@page + 1}
          disabled={@page >= @last_page}
        >
          Next
        </button>
      </nav>

      <div :if={@rows == []} id="examples-empty" class="cupel-empty">
        <p>{no_examples()}</p>
      </div>
    </div>
    """
  end

  defp not_found, do: @not_found
  defp no_examples, do: @no_examples
end
