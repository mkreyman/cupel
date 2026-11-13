defmodule Cupel.Web.ExperimentListLive do
  @moduledoc false

  # The experiments list at <path>/experiments (US-1.17): one row per experiment the viewer
  # may see, newest first, 50 per page, optionally narrowed to one dataset. The dataset
  # filter and the page live in the URL; handle_params/3 is the single load point. A failed
  # load sets the error flash and keeps the rows of the last successful one, and a first
  # load that fails shows the flash alone, never the empty state.

  use Phoenix.LiveView

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Web.{Experiments, Format, Load}

  @empty "No experiments yet. Run mix cupel.eval YourEval against a dataset; its results appear here as they are stored."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Experiments",
       cupel_nav: :experiments,
       rows: [],
       count: 0,
       page: 1,
       dataset_id: nil,
       datasets: [],
       empty: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, %{assigns: %{cupel_scopes: []}} = socket) do
    # Let in with no scope: nothing to show, and no Evals call to make.
    {:noreply, assign(socket, rows: [], count: 0, empty: :no_scopes)}
  end

  def handle_params(params, _uri, socket) do
    dataset_id = Experiments.parse_id(params["dataset_id"])
    page = Experiments.parse_page(params["page"])
    {:noreply, load(socket, dataset_id, page)}
  end

  @impl Phoenix.LiveView
  def handle_event("filter", params, socket) do
    dataset_id = Experiments.parse_id(params["dataset_id"])
    {:noreply, push_patch(socket, to: path(socket, dataset_id, 1))}
  end

  def handle_event("page", %{"page" => page}, socket) do
    page = Experiments.parse_page(page)
    {:noreply, push_patch(socket, to: path(socket, socket.assigns.dataset_id, page))}
  end

  defp load(socket, dataset_id, page) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    base = [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
    opts = if dataset_id, do: [{:dataset_id, dataset_id} | base], else: base
    timeout = [timeout_message: Load.timeout_no_range_message()]

    with {:ok, datasets, socket} <-
           Load.result(socket, Datasets.list_datasets(base ++ [limit: 50]), timeout),
         socket = assign(socket, datasets: datasets, dataset_id: dataset_id),
         {:ok, count, socket} <- Load.result(socket, Evals.count_experiments(opts), timeout),
         :ok <- Experiments.within_last_page(count, page),
         {:ok, rows, socket} <-
           Load.result(
             socket,
             Evals.list_experiments(opts ++ Experiments.page_opts(page)),
             timeout
           ) do
      assign(socket,
        rows: rows,
        count: count,
        page: page,
        empty: if(rows == [], do: :none)
      )
    else
      {:past_end, last} -> push_patch(socket, to: path(socket, dataset_id, last, true))
      {:error, socket} -> socket
    end
  end

  # A past-the-end redirect writes its page even when it is 1, so the URL says where it
  # landed.
  defp path(socket, dataset_id, page, explicit? \\ false) do
    page = if explicit?, do: page, else: Experiments.page_param(page)
    Experiments.list_path(socket.assigns.cupel_path, dataset_id: dataset_id, page: page)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    size = Experiments.page_size()

    assigns =
      assign(assigns,
        first: (assigns.page - 1) * size + 1,
        last_row: (assigns.page - 1) * size + length(assigns.rows),
        last_page: Experiments.last_page(assigns.count)
      )

    ~H"""
    <h1 id="cupel-page-title">Experiments</h1>

    <form
      :if={@empty != :no_scopes}
      id="experiments-dataset-filter"
      class="cupel-filters"
      phx-change="filter"
      phx-submit="filter"
    >
      <label class="cupel-field">
        <span>Dataset</span>
        <select id="experiments-dataset" name="dataset_id">
          <option value="" selected={is_nil(@dataset_id)}>All datasets</option>
          <option :for={d <- @datasets} value={d.id} selected={@dataset_id == d.id}>
            {d.name}
          </option>
          <%!-- A filter from the URL naming a dataset outside the 50 listed stays visible. --%>
          <option :if={@dataset_id && not Enum.any?(@datasets, &(&1.id == @dataset_id))}
            value={@dataset_id}
            selected
          >
            Dataset {@dataset_id}
          </option>
        </select>
      </label>
    </form>

    <table :if={@rows != []} id="experiments" class="cupel-traces cupel-cards">
      <thead>
        <tr>
          <th scope="col">Name</th>
          <th scope="col">Status</th>
          <th scope="col">Dataset</th>
          <th scope="col">Task version</th>
          <th scope="col" class="cupel-num">Results</th>
          <th scope="col">Started</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={x <- @rows} id={"experiment-#{x.id}"} class="cupel-experiment cupel-card">
          <td class="cupel-cell-name">
            <.link navigate={Experiments.experiment_path(@cupel_path, x.id)}>{x.name}</.link>
          </td>
          <td class="cupel-cell-status">
            <span class={["cupel-status", "cupel-run-#{Experiments.status(x)}"]}>
              {Experiments.status_label(Experiments.status(x))}
            </span>
          </td>
          <td class="cupel-cell-dataset">{x.dataset_name}</td>
          <td class="cupel-cell-version">{x.task_version}</td>
          <td class="cupel-cell-results cupel-num">{Format.tokens(x.result_count)}</td>
          <td class="cupel-cell-started">{Format.timestamp(x.started_at)}</td>
        </tr>
      </tbody>
    </table>

    <nav :if={@empty != :no_scopes and @count > 0} class="cupel-pager" aria-label="Pages">
      <button
        id="experiments-prev"
        type="button"
        phx-click="page"
        phx-value-page={@page - 1}
        disabled={@page <= 1}
      >
        Previous
      </button>
      <span class="cupel-page-info">Showing {@first}-{@last_row} of {@count}</span>
      <button
        id="experiments-next"
        type="button"
        phx-click="page"
        phx-value-page={@page + 1}
        disabled={@page >= @last_page}
      >
        Next
      </button>
    </nav>

    <div :if={@empty} id="experiments-empty" class="cupel-empty">
      <p :if={@empty == :no_scopes}>{Load.no_scopes_message()}</p>
      <p :if={@empty == :none}>{empty()}</p>
    </div>
    """
  end

  defp empty, do: @empty
end
