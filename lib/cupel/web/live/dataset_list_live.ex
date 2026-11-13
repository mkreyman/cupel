defmodule Cupel.Web.DatasetListLive do
  @moduledoc false

  # The datasets at <path>/datasets: one row per dataset the viewer's scopes allow, newest
  # first, 50 a page (US-1.16). The page lives in the URL, so a reload or another node
  # rebuilds the same view; handle_params/3 is the single load point. Every Cupel.Datasets
  # call passes the viewer's scopes, the config and the configured timeout. A failed load
  # sets the error flash and keeps the rows of the last successful one; a failed first load
  # shows only the flash, never the empty state.

  use Phoenix.LiveView

  alias Cupel.Datasets
  alias Cupel.Web.{Format, Load}

  @page_size 50
  @no_datasets ~s(No datasets yet. Open a trace, select a span and choose "Add to dataset".)

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Datasets",
       cupel_nav: :datasets,
       rows: [],
       count: 0,
       page: 1,
       loaded?: false
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, %{assigns: %{cupel_scopes: []}} = socket) do
    # Let in with no scope: nothing to show, and no Datasets call to make.
    {:noreply, assign(socket, rows: [], count: 0, page: 1, loaded?: true)}
  end

  def handle_params(params, _uri, socket) do
    {:noreply, load(socket, parse_page(params["page"]))}
  end

  @impl Phoenix.LiveView
  def handle_event("page", %{"page" => page}, socket) do
    {:noreply, push_patch(socket, to: url(socket, parse_page(page)))}
  end

  ## Loading

  # The page first, then the count: an empty page past the first asks the count whether to
  # move to the last page.
  defp load(socket, page) do
    opts = opts(socket)
    page_opts = [limit: @page_size, offset: (page - 1) * @page_size]

    with {:ok, rows, socket} <- result(socket, Datasets.list_datasets(opts ++ page_opts)),
         {:ok, count, socket} <- result(socket, Datasets.count_datasets(opts)),
         :ok <- within_last_page(rows, count, page) do
      assign(socket, rows: Enum.map(rows, &row/1), count: count, page: page, loaded?: true)
    else
      {:past_end, last} -> push_patch(socket, to: url(socket, last))
      {:error, socket} -> socket
    end
  end

  defp opts(socket) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
  end

  defp result(socket, result),
    do: Load.result(socket, result, timeout_message: Load.timeout_no_range_message())

  defp within_last_page([], count, page) when count > 0 and page > 1,
    do: {:past_end, last_page(count)}

  defp within_last_page(_rows, _count, _page), do: :ok

  defp row(dataset) do
    %{
      id: dataset.id,
      name: dataset.name,
      description: dataset.description,
      scope: dataset.scope,
      count: dataset.example_count || 0,
      created: Format.timestamp(dataset.inserted_at)
    }
  end

  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp last_page(count), do: max(div(count + @page_size - 1, @page_size), 1)

  defp url(socket, 1), do: datasets_path(socket.assigns.cupel_path)

  defp url(socket, page),
    do: datasets_path(socket.assigns.cupel_path) <> "?" <> URI.encode_query(page: page)

  defp datasets_path(base), do: String.trim_trailing(base, "/") <> "/datasets"

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns,
        no_scopes?: assigns.cupel_scopes == [],
        first: (assigns.page - 1) * @page_size + 1,
        last_row: (assigns.page - 1) * @page_size + length(assigns.rows),
        last_page: last_page(assigns.count)
      )

    ~H"""
    <h1 id="cupel-page-title">Datasets</h1>

    <table :if={@rows != []} id="datasets" class="cupel-table">
      <thead>
        <tr>
          <th scope="col">Name</th>
          <th scope="col">Description</th>
          <th scope="col">Scope</th>
          <th scope="col" class="cupel-num">Examples</th>
          <th scope="col">Created</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={row <- @rows} id={"dataset-#{row.id}"} class="cupel-row cupel-dataset">
          <td class="cupel-cell-name" data-label="Name">
            <.link navigate={Format.dataset_path(@cupel_path, row.id)}>{row.name}</.link>
          </td>
          <td class="cupel-cell-description" data-label="Description">{row.description}</td>
          <td class="cupel-cell-scope" data-label="Scope">{row.scope}</td>
          <td class="cupel-cell-count cupel-num" data-label="Examples">{row.count}</td>
          <td class="cupel-cell-started" data-label="Created">{row.created}</td>
        </tr>
      </tbody>
    </table>

    <nav :if={not @no_scopes? and @count > 0} class="cupel-pager" aria-label="Pages">
      <button
        id="datasets-prev"
        type="button"
        phx-click="page"
        phx-value-page={@page - 1}
        disabled={@page <= 1}
      >
        Previous
      </button>
      <span id="datasets-page-info" class="cupel-page-info">
        Showing {@first}-{@last_row} of {@count}
      </span>
      <button
        id="datasets-next"
        type="button"
        phx-click="page"
        phx-value-page={@page + 1}
        disabled={@page >= @last_page}
      >
        Next
      </button>
    </nav>

    <div :if={@loaded? and @rows == []} id="datasets-empty" class="cupel-empty">
      <p :if={@no_scopes?}>{Load.no_scopes_message()}</p>
      <p :if={not @no_scopes?}>{no_datasets()}</p>
    </div>
    """
  end

  defp no_datasets, do: @no_datasets
end
