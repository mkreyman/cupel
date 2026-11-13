defmodule Cupel.Web.ExperimentCompareLive do
  @moduledoc false

  # Two experiments of one dataset side by side at <path>/experiments/compare?a=&b=
  # (US-1.17): per example and per scorer, A's score, B's score and B - A, with a header row
  # of the two means (from Cupel.Evals.summary/2) and their difference. 50 examples per
  # page; the page count comes from the shared dataset's example count, since compare has
  # one row per example.
  #
  # The table needs a desktop: below 1024 px a CSS media query hides it and shows
  # #compare-desktop-only instead. The server always renders both.

  use Phoenix.LiveView

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Web.{Experiments, Load}

  @refused "These experiments ran on different datasets, so their scores cannot be compared. Pick two experiments of the same dataset."
  @desktop_only "Comparing experiments needs a screen at least 1024 px wide. Open this page on a desktop."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Compare experiments",
       cupel_nav: :experiments,
       a: nil,
       b: nil,
       state: :loading,
       experiments: nil,
       means: nil,
       rows: [],
       count: 0,
       page: 1,
       scorers: []
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    a = Experiments.parse_id(params["a"])
    b = Experiments.parse_id(params["b"])
    page = Experiments.parse_page(params["page"])
    {:noreply, socket |> assign(a: a, b: b) |> load(page)}
  end

  @impl Phoenix.LiveView
  def handle_event("page", %{"page" => page}, socket) do
    page = Experiments.page_param(Experiments.parse_page(page))
    {:noreply, push_patch(socket, to: path(socket, page))}
  end

  ## Loading

  defp load(%{assigns: %{cupel_scopes: []}} = socket, _page), do: set_state(socket, :not_found)
  defp load(%{assigns: %{a: nil}} = socket, _page), do: set_state(socket, :not_found)
  defp load(%{assigns: %{b: nil}} = socket, _page), do: set_state(socket, :not_found)

  defp load(socket, page) do
    %{a: a, b: b} = socket.assigns

    with {:ok, xa, socket} <- experiment(socket, a),
         {:ok, xb, socket} <- experiment(socket, b),
         :ok <- same_dataset(xa, xb),
         {:ok, count, socket} <-
           Load.result(
             socket,
             Datasets.count_examples(xa.dataset_id, opts(socket)),
             timeout()
           ),
         :ok <- within(count, page),
         {:ok, sa, socket} <- summary(socket, a),
         {:ok, sb, socket} <- summary(socket, b),
         {:ok, rows, socket} <- compare(socket, a, b, page) do
      results = Enum.flat_map(rows, &[&1.a, &1.b])

      assign(socket,
        state: :ok,
        experiments: {xa, xb},
        means: {sa.means, sb.means},
        rows: rows,
        count: count,
        page: page,
        scorers: Experiments.scorer_names([sa.means, sb.means], results)
      )
    else
      :not_found -> socket |> clear_flash(:error) |> set_state(:not_found)
      :different_datasets -> socket |> clear_flash(:error) |> set_state(:refused)
      {:past_end, last} -> push_patch(socket, to: path(socket, last))
      {:error, socket} -> socket
    end
  end

  defp experiment(socket, id) do
    case Evals.get_experiment(id, opts(socket)) do
      {:error, :not_found} -> :not_found
      result -> Load.result(socket, result, timeout())
    end
  end

  defp compare(socket, a, b, page) do
    case Evals.compare(a, b, opts(socket) ++ Experiments.page_opts(page)) do
      {:error, reason} when reason in [:not_found, :different_datasets] -> reason
      other -> Load.result(socket, other, timeout())
    end
  end

  defp same_dataset(%{dataset_id: d}, %{dataset_id: d}), do: :ok
  defp same_dataset(_, _), do: :different_datasets

  defp within(count, page), do: Experiments.within_last_page(count, page)

  # An experiment deleted between the reads is not found, like one that never existed.
  defp summary(socket, id) do
    case Evals.summary(id, opts(socket)) do
      {:error, :not_found} -> :not_found
      other -> Load.result(socket, other, timeout())
    end
  end

  defp set_state(socket, state),
    do: assign(socket, state: state, experiments: nil, means: nil, rows: [], count: 0)

  defp opts(socket) do
    %{cupel_config: config, cupel_scopes: scopes} = socket.assigns
    [config: config, scopes: scopes, timeout: config.dashboard_query_timeout]
  end

  defp timeout, do: [timeout_message: Load.timeout_no_range_message()]

  defp path(socket, page) do
    %{cupel_path: base, a: a, b: b} = socket.assigns
    Experiments.compare_path(base, a, b, page: page)
  end

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    size = Experiments.page_size()

    assigns =
      assign(assigns,
        first: (assigns.page - 1) * size + 1,
        last_row: (assigns.page - 1) * size + length(assigns.rows),
        last_page: Experiments.last_page(assigns.count),
        refused: @refused,
        desktop_only: @desktop_only
      )

    ~H"""
    <.link id="cupel-back" class="cupel-back" navigate={Experiments.list_path(@cupel_path)}>
      All experiments
    </.link>

    <div :if={@state == :not_found} id="experiment-not-found" class="cupel-empty">
      <p>{Experiments.not_found()}</p>
    </div>

    <div :if={@state == :refused} id="compare-refused" class="cupel-empty">
      <p>{@refused}</p>
    </div>

    <%= if @state == :ok do %>
      <% {xa, xb} = @experiments %>
      <% {ma, mb} = @means %>
      <h1 id="cupel-page-title">Compare experiments</h1>
      <p class="cupel-note">
        Dataset {xa.dataset_name}: A is
        <.link navigate={Experiments.experiment_path(@cupel_path, xa.id)}>{xa.name}</.link>, B is
        <.link navigate={Experiments.experiment_path(@cupel_path, xb.id)}>{xb.name}</.link>.
      </p>

      <p id="compare-desktop-only" class="cupel-empty cupel-compare-desktop-only">
        {@desktop_only}
      </p>

      <div class="cupel-compare-wrap">
        <table id="compare" class="cupel-traces cupel-compare">
          <thead>
            <tr>
              <th scope="col" rowspan="2">Example</th>
              <th :for={name <- @scorers} scope="colgroup" colspan="3">{name}</th>
            </tr>
            <tr>
              <%= for _name <- @scorers do %>
                <th scope="col" class="cupel-num">A</th>
                <th scope="col" class="cupel-num">B</th>
                <th scope="col" class="cupel-num">B − A</th>
              <% end %>
            </tr>
            <tr id="compare-means" class="cupel-compare-means">
              <th scope="row">Mean</th>
              <%= for name <- @scorers do %>
                <% a = mean(ma, name) %>
                <% b = mean(mb, name) %>
                <% {diff, dir} = Experiments.diff(a, b) %>
                <td class="cupel-compare-a cupel-num" data-scorer={name}>{dash(a)}</td>
                <td class="cupel-compare-b cupel-num" data-scorer={name}>{dash(b)}</td>
                <td class={["cupel-compare-diff cupel-num", "cupel-diff-#{dir}"]} data-scorer={name}>
                  {diff}
                </td>
              <% end %>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows} id={"compare-row-#{row.example.id}"} class="cupel-compare-row">
              <th scope="row" class="cupel-cell-input">
                {Experiments.input_text(row.example, 120)}
              </th>
              <%= for name <- @scorers do %>
                <% a = Experiments.score_value(row.a, name) %>
                <% b = Experiments.score_value(row.b, name) %>
                <% {diff, dir} = Experiments.diff(a, b) %>
                <td class="cupel-compare-a cupel-num" data-scorer={name}>{cell(row.a, name)}</td>
                <td class="cupel-compare-b cupel-num" data-scorer={name}>{cell(row.b, name)}</td>
                <td class={["cupel-compare-diff cupel-num", "cupel-diff-#{dir}"]} data-scorer={name}>
                  {diff}
                </td>
              <% end %>
            </tr>
          </tbody>
        </table>

        <nav :if={@count > 0} class="cupel-pager" aria-label="Pages">
          <button
            id="compare-prev"
            type="button"
            phx-click="page"
            phx-value-page={@page - 1}
            disabled={@page <= 1}
          >
            Previous
          </button>
          <span class="cupel-page-info">Showing {@first}-{@last_row} of {@count}</span>
          <button
            id="compare-next"
            type="button"
            phx-click="page"
            phx-value-page={@page + 1}
            disabled={@page >= @last_page}
          >
            Next
          </button>
        </nav>
      </div>
    <% end %>
    """
  end

  defp mean(means, name) do
    case Map.get(means, name) do
      {mean, _n} -> mean
      nil -> nil
    end
  end

  defp dash(nil), do: "—"
  defp dash(value), do: Experiments.score(value)

  # A score for an OK result, the status label for any other, a dash for no result or a
  # scorer that left no number.
  defp cell(nil, _name), do: "—"

  defp cell(%{status: :ok} = result, name) do
    case Experiments.score_cell(result, name) do
      {:score, value, _reason} -> Experiments.score(value)
      {:error, _} -> "Scorer error"
      :none -> "—"
    end
  end

  defp cell(result, _name), do: Experiments.result_label(result)
end
