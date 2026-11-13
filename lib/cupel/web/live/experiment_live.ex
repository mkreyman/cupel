defmodule Cupel.Web.ExperimentLive do
  @moduledoc false

  # One experiment at <path>/experiments/:id (US-1.17): its status, the summary over all
  # results (Cupel.Evals.summary/2), its results 50 per page by example id, and a picker of
  # the other experiments of its dataset to compare it with.
  #
  # Progress is polling, not PubSub: the run lives in another OS process (a mix task) that
  # shares nothing with the host but the database, so while the status is Running the
  # screen re-reads the summary and the current page every 2 s, and stops once it is
  # Finished or Stopped. The timer ref is kept in assigns so a page change or the end of the
  # run cancels it. A failed load shows the error flash and keeps the last rows; a first
  # load that fails shows only the flash, never the not-found text.

  use Phoenix.LiveView

  alias Cupel.Evals
  alias Cupel.Web.{Experiments, Load}

  @refresh_ms 2_000
  @compare_none "Run another experiment on this dataset to compare it with this one."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Experiment",
       cupel_nav: :experiments,
       id: nil,
       state: :loading,
       experiment: nil,
       summary: nil,
       status: nil,
       results: [],
       count: 0,
       page: 1,
       scorers: [],
       others: [],
       refresh_timer: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    id = Experiments.parse_id(params["id"])
    page = Experiments.parse_page(params["page"])
    {:noreply, socket |> assign(id: id) |> load(page) |> schedule()}
  end

  @impl Phoenix.LiveView
  def handle_event("compare", %{"b" => b}, socket) do
    case Experiments.parse_id(b) do
      nil ->
        {:noreply, socket}

      b ->
        path = Experiments.compare_path(socket.assigns.cupel_path, socket.assigns.id, b)
        {:noreply, push_navigate(socket, to: path)}
    end
  end

  def handle_event("page", %{"page" => page}, socket) do
    path = page_path(socket, Experiments.page_param(Experiments.parse_page(page)))
    {:noreply, push_patch(socket, to: path)}
  end

  @impl Phoenix.LiveView
  def handle_info(:refresh, socket) do
    socket = assign(socket, refresh_timer: nil)
    {:noreply, socket |> refresh() |> schedule()}
  end

  @impl Phoenix.LiveView
  def terminate(_reason, socket), do: cancel(socket)

  ## Loading

  defp load(%{assigns: %{cupel_scopes: []}} = socket, _page), do: not_found(socket)
  defp load(%{assigns: %{id: nil}} = socket, _page), do: not_found(socket)

  defp load(socket, page) do
    case Evals.get_experiment(socket.assigns.id, opts(socket)) do
      {:error, :not_found} ->
        socket |> clear_flash(:error) |> not_found()

      result ->
        with {:ok, experiment, socket} <- Load.result(socket, result, timeout()),
             {:ok, others, socket} <- Load.result(socket, others(socket, experiment), timeout()),
             socket = assign(socket, experiment: experiment, others: others),
             {:ok, socket} <- load_page(socket, page) do
          assign(socket, page_title: experiment.name)
        else
          other -> page_failed(other)
        end
    end
  end

  # The summary and one page of results: the part the refresh tick re-reads.
  defp load_page(socket, page) do
    id = socket.assigns.id

    with {:ok, summary, socket} <- summary(socket),
         {:ok, count, socket} <-
           Load.result(socket, Evals.count_results(id, opts(socket)), timeout()),
         :ok <- within(socket, count, page),
         {:ok, results, socket} <-
           Load.result(
             socket,
             Evals.list_results(id, opts(socket) ++ Experiments.page_opts(page)),
             timeout()
           ) do
      {:ok,
       assign(socket,
         state: :ok,
         summary: summary,
         status: Experiments.status(summary),
         count: count,
         page: page,
         results: results,
         scorers: Experiments.scorer_names([summary.means], results)
       )}
    end
  end

  defp within(socket, count, page) do
    case Experiments.within_last_page(count, page) do
      :ok -> :ok
      {:past_end, last} -> {:past_end, push_patch(socket, to: page_path(socket, last))}
    end
  end

  # Deleted (its dataset deleted) since the page loaded: the screen says not found.
  defp summary(socket) do
    case Evals.summary(socket.assigns.id, opts(socket)) do
      {:error, :not_found} -> {:not_found, socket}
      other -> Load.result(socket, other, timeout())
    end
  end

  defp page_failed({:past_end, socket}), do: socket
  defp page_failed({:error, socket}), do: socket
  defp page_failed({:not_found, socket}), do: socket |> clear_flash(:error) |> not_found()

  # Up to 50 other experiments of the same dataset, newest first.
  defp others(socket, experiment) do
    opts = opts(socket) ++ [dataset_id: experiment.dataset_id, limit: 51]

    with {:ok, rows} <- Evals.list_experiments(opts) do
      {:ok, rows |> Enum.reject(&(&1.id == experiment.id)) |> Enum.take(50)}
    end
  end

  defp refresh(%{assigns: %{state: :ok}} = socket) do
    case load_page(socket, socket.assigns.page) do
      {:ok, socket} -> socket
      other -> page_failed(other)
    end
  end

  defp refresh(socket), do: socket

  defp not_found(socket) do
    assign(socket, state: :not_found, experiment: nil, summary: nil, results: [], count: 0)
  end

  defp opts(socket) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
  end

  defp timeout, do: [timeout_message: Load.timeout_no_range_message()]

  defp page_path(socket, page),
    do: Experiments.experiment_path(socket.assigns.cupel_path, socket.assigns.id, page: page)

  ## The refresh timer: armed only while Running on a connected socket, one at a time.

  defp schedule(socket) do
    socket = cancel_timer(socket)

    if connected?(socket) and socket.assigns.state == :ok and socket.assigns.status == :running do
      assign(socket, refresh_timer: Process.send_after(self(), :refresh, @refresh_ms))
    else
      socket
    end
  end

  defp cancel_timer(socket) do
    cancel(socket)
    assign(socket, refresh_timer: nil)
  end

  defp cancel(%{assigns: %{refresh_timer: ref}}) when is_reference(ref) do
    Process.cancel_timer(ref)
    :ok
  end

  defp cancel(_socket), do: :ok

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    size = Experiments.page_size()

    assigns =
      assign(assigns,
        first: (assigns.page - 1) * size + 1,
        last_row: (assigns.page - 1) * size + length(assigns.results),
        last_page: Experiments.last_page(assigns.count),
        compare_none: @compare_none
      )

    ~H"""
    <.link id="cupel-back" class="cupel-back" navigate={Experiments.list_path(@cupel_path)}>
      All experiments
    </.link>

    <div :if={@state == :not_found} id="experiment-not-found" class="cupel-empty">
      <p>{Experiments.not_found()}</p>
    </div>

    <%= if @state == :ok do %>
      <h1 id="cupel-page-title">{@experiment.name}</h1>
      <p class="cupel-note">
        Dataset {@experiment.dataset_name}<span :if={@experiment.task_version}>
          · task version {@experiment.task_version}</span>
      </p>

      <p id="experiment-status" class={["cupel-run-status", "cupel-run-#{@status}"]} role="status">
        {Experiments.status_text(@status, @summary)}
      </p>

      <section id="experiment-summary" class="cupel-summary" aria-label="Summary">
        <dl>
          <div :for={{name, {mean, n}} <- Enum.sort(@summary.means)} data-scorer={name}>
            <dt>{name}</dt>
            <dd>
              <span class="cupel-summary-mean">{Experiments.score(mean)}</span>
              <span class="cupel-summary-n">over {n}</span>
            </dd>
          </div>
          <div>
            <dt>Errors</dt>
            <dd id="summary-errors">{@summary.errors}</dd>
          </div>
          <div>
            <dt>Timed out</dt>
            <dd id="summary-timeouts">{@summary.timeouts}</dd>
          </div>
        </dl>
      </section>

      <form
        :if={@others != []}
        id="compare-with"
        class="cupel-filters cupel-compare-with"
        phx-submit="compare"
      >
        <label class="cupel-field cupel-field-wide">
          <span>Compare with</span>
          <select id="compare-with-select" name="b">
            <option :for={x <- @others} value={x.id}>{Experiments.label(x)}</option>
          </select>
        </label>
        <button type="submit" class="cupel-button cupel-button-primary">Compare</button>
      </form>
      <p :if={@others == []} id="compare-none" class="cupel-note">{@compare_none}</p>

      <table :if={@results != []} id="experiment-results" class="cupel-traces cupel-cards">
        <thead>
          <tr>
            <th scope="col">Input</th>
            <th scope="col">Output</th>
            <th :for={name <- @scorers} scope="col" class="cupel-num">{name}</th>
            <th scope="col">Status</th>
            <th scope="col">Error</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={r <- @results} id={"result-#{r.id}"} class="cupel-result cupel-card">
            <td class="cupel-cell-input">{Experiments.input_text(r.example, 200)}</td>
            <td class="cupel-cell-output">{Experiments.output_text(r, 200)}</td>
            <td :for={name <- @scorers} class="cupel-cell-score cupel-num" data-scorer={name}>
              <.score_cell cell={Experiments.score_cell(r, name)} name={name} />
            </td>
            <td class="cupel-cell-status">
              <span class={["cupel-status", r.status != :ok && "cupel-status-error"]}>
                {Experiments.result_label(r)}
              </span>
            </td>
            <td class="cupel-cell-error">{r.error}</td>
          </tr>
        </tbody>
      </table>

      <nav :if={@count > 0} class="cupel-pager" aria-label="Pages">
        <button
          id="results-prev"
          type="button"
          phx-click="page"
          phx-value-page={@page - 1}
          disabled={@page <= 1}
        >
          Previous
        </button>
        <span class="cupel-page-info">Showing {@first}-{@last_row} of {@count}</span>
        <button
          id="results-next"
          type="button"
          phx-click="page"
          phx-value-page={@page + 1}
          disabled={@page >= @last_page}
        >
          Next
        </button>
      </nav>
    <% end %>
    """
  end

  attr :cell, :any, required: true
  attr :name, :string, required: true

  defp score_cell(%{cell: {:score, value, reason}} = assigns) do
    assigns = assign(assigns, value: value, reason: reason)

    ~H"""
    <span class="cupel-score-label">{@name}</span>
    <span class="cupel-score">{Experiments.score(@value)}</span>
    <span :if={@reason} class="cupel-score-reason">{@reason}</span>
    """
  end

  defp score_cell(%{cell: {:error, text}} = assigns) do
    assigns = assign(assigns, text: text)

    ~H"""
    <span class="cupel-score-label">{@name}</span>
    <span class="cupel-score-error">{@text}</span>
    """
  end

  defp score_cell(assigns), do: ~H""
end
