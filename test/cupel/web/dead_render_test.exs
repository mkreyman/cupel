defmodule Cupel.Web.DeadRenderTest do
  # Hardening #11 item 21: every dashboard page used to read the database twice per page
  # load, once in the dead (HTTP) render and again in the connected mount. The dead render
  # now reads nothing; the connected mount reads once.
  use Cupel.ConnCase, async: true

  alias Cupel.{Datasets, Experiment, Store}
  alias Cupel.Test.Repo

  @states ~w(cupel-traces-empty cupel-trace-empty experiments-empty experiment-not-found
             datasets-empty dataset-not-found examples-empty)

  defp viewer(conn), do: viewer_conn(conn, %{"can_view" => true, "scopes" => :all})

  # Each query this test's own processes run (the test process for the dead render, a
  # LiveView it started for the connected one) is sent to the test as {:query, pid}.
  setup do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:cupel, :test, :repo, :query],
      fn _, _, _, _ ->
        if self() == test or test in Process.get(:"$callers", []),
          do: send(test, {:query, self()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    [span] = trace(spans: 1, scope: "acme")
    assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
    {:ok, dataset} = Datasets.create_dataset(dataset(scope: "acme"), config: config())
    {:ok, _} = Datasets.add_example(dataset, example([]), config: config())

    row = experiment(dataset_id: dataset.id, scope: dataset.scope)
    {1, [experiment]} = Repo.insert_all(Experiment, [row], returning: [:id])

    paths = [
      "/cupel",
      "/cupel/traces/#{span.trace_id}",
      "/cupel/datasets",
      "/cupel/datasets/#{dataset.id}",
      "/cupel/experiments",
      "/cupel/experiments/#{experiment.id}",
      "/cupel/experiments/compare?a=#{experiment.id}&b=#{experiment.id}"
    ]

    flush_queries()
    %{paths: paths}
  end

  defp flush_queries do
    receive do
      {:query, _} -> flush_queries()
    after
      0 -> :ok
    end
  end

  defp queries_by(pid, acc \\ 0) do
    receive do
      {:query, ^pid} -> queries_by(pid, acc + 1)
    after
      0 -> acc
    end
  end

  test "the dead render of every page runs no query", %{conn: conn, paths: paths} do
    for path <- paths do
      conn = conn |> viewer() |> get(path)
      html = html_response(conn, 200)
      assert html =~ "cupel-nav", path
      assert queries_by(self()) == 0, "#{path}: the dead render queried the database"

      # Nothing is loaded yet, so no page claims to be empty or not found.
      for id <- @states, do: refute(html =~ ~s(id="#{id}"), "#{path} renders ##{id}")
    end
  end

  test "the connected mount still loads the page", %{conn: conn, paths: [list, detail | _]} do
    {:ok, view, _} = conn |> viewer() |> live(list)
    assert has_element?(view, "tr.cupel-trace")

    {:ok, view, _} = build_conn() |> viewer() |> live(detail)
    assert has_element?(view, "#cupel-span-panel")
  end
end
