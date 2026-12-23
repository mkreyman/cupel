defmodule Cupel.Web.ExperimentsLiveTest do
  # US-1.17: the experiments list, one experiment's results and the compare screen.
  use Cupel.ConnCase, async: true

  alias Cupel.Datasets
  alias Cupel.Experiment
  alias Cupel.Result

  @empty "No experiments yet. Run mix cupel.eval YourEval against a dataset; its results appear here as they are stored."
  @no_scopes "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope."
  @not_found "This experiment does not exist, or it is outside the scopes you can see."
  @compare_none "Run another experiment on this dataset to compare it with this one."
  @refused "These experiments ran on different datasets, so their scores cannot be compared. Pick two experiments of the same dataset."
  @desktop_only "Comparing experiments needs a screen at least 1024 px wide. Open this page on a desktop."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @timeout "Cupel could not load this page in time. Try again in a moment."

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp dataset!(attrs) do
    {:ok, ds} = Datasets.create_dataset(dataset(attrs), config: config())
    ds
  end

  defp examples!(ds, n) do
    for i <- 1..n do
      {:ok, ex} =
        Datasets.add_example(ds, example(input: %{"q" => "question #{i}"}), config: config())

      ex
    end
  end

  defp experiment!(ds, attrs \\ []) do
    row = experiment(Keyword.merge([dataset_id: ds.id, scope: ds.scope], attrs))
    {1, [%{id: id}]} = Repo.insert_all(Experiment, [row], returning: [:id])
    id
  end

  defp experiments!(ds, n) do
    rows = for _ <- 1..n, do: experiment(dataset_id: ds.id, scope: ds.scope)
    {^n, ids} = Repo.insert_all(Experiment, rows, returning: [:id])
    Enum.map(ids, & &1.id)
  end

  defp result!(experiment_id, example, attrs \\ []) do
    row = result(Keyword.merge([experiment_id: experiment_id, example_id: example.id], attrs))
    {1, [%{id: id}]} = Repo.insert_all(Result, [row], returning: [:id])
    id
  end

  defp page(view), do: :sys.get_state(view.pid).socket.assigns.page

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp exact(s), do: %{"exact_match" => %{"score" => s, "details" => %{}}}

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  # TC-1.17.2 (AC-1.17.1)
  describe "the list" do
    test "paging, the dataset filter and scope", %{conn: conn} do
      d1 = dataset!(scope: "exp-t1", name: "d1")
      d2 = dataset!(scope: "exp-t1", name: "d2")
      d3 = dataset!(scope: "exp-t2", name: "d3")
      experiments!(d1, 51)
      [only_d2] = experiments!(d2, 1)
      [hidden] = experiments!(d3, 1)
      conn = viewer(conn, ["exp-t1"])

      {:ok, view, _} = live(conn, "/cupel/experiments")
      assert length(ids(view, "tr.cupel-experiment")) == 50
      refute has_element?(view, "#experiment-#{hidden}")
      assert has_element?(view, "#experiments-prev[disabled]")

      view |> element("#experiments-next") |> render_click()
      assert_patch(view, "/cupel/experiments?page=2")
      assert length(ids(view, "tr.cupel-experiment")) == 2
      refute has_element?(view, "#experiment-#{hidden}")

      # The filter offers the viewer's datasets only.
      assert has_element?(view, "#experiments-dataset-filter option[value='#{d2.id}']", "d2")
      refute has_element?(view, "#experiments-dataset-filter option[value='#{d3.id}']")

      view
      |> form("#experiments-dataset-filter", %{dataset_id: d2.id})
      |> render_change()

      assert_patch(view, "/cupel/experiments?dataset_id=#{d2.id}")
      assert ids(view, "tr.cupel-experiment") == ["experiment-#{only_d2}"]
      assert has_element?(view, "#experiment-#{only_d2} .cupel-cell-dataset", "d2")

      assert has_element?(
               view,
               "#experiment-#{only_d2} a[href='/cupel/experiments/#{only_d2}']"
             )

      # A page past the last moves to the last page. LiveView 1.2 applies a push_patch from
      # the first handle_params inside the mount, so there is no redirect to follow (as in
      # TC-1.11.6): the view arrives on page 2.
      {:ok, view, _} = live(conn, "/cupel/experiments?page=9")
      assert page(view) == 2
      assert length(ids(view, "tr.cupel-experiment")) == 2
      refute has_element?(view, "#experiments-empty")
    end

    test "a row's cells", %{conn: conn} do
      ds = dataset!(scope: "exp-t1", name: "tickets")
      [ex1, ex2] = examples!(ds, 2)
      done = experiment!(ds, name: "v1", task_version: "p1", finished_at: DateTime.utc_now())
      result!(done, ex1)
      result!(done, ex2)
      running = experiment!(ds, name: "v2")
      stopped = experiment!(ds, name: "v3", started_at: ago(600))

      {:ok, view, _} = live(viewer(conn, ["exp-t1"]), "/cupel/experiments")

      assert has_element?(view, "#experiment-#{done} .cupel-cell-name", "v1")
      assert has_element?(view, "#experiment-#{done} .cupel-cell-version", "p1")
      assert has_element?(view, "#experiment-#{done} .cupel-cell-status", "Finished")
      assert has_element?(view, "#experiment-#{done} .cupel-cell-results", "2")
      assert has_element?(view, "#experiment-#{done} .cupel-cell-started", "UTC")
      assert has_element?(view, "#experiment-#{running} .cupel-cell-status", "Running")
      assert has_element?(view, "#experiment-#{stopped} .cupel-cell-status", "Stopped")
    end
  end

  # TC-1.17.3 (AC-1.17.2)
  describe "empty and failing" do
    test "no experiments, none under a filter, and no scopes", %{conn: conn} do
      {:ok, view, _} = live(viewer(conn, :all), "/cupel/experiments")
      assert text(view, "#experiments-empty") == @empty
      refute has_element?(view, "#experiments-next")

      d1 = dataset!(scope: "exp-t1")
      d2 = dataset!(scope: "exp-t1")
      experiment!(d1)

      {:ok, view, _} = live(viewer(conn, :all), "/cupel/experiments?dataset_id=#{d2.id}")
      assert text(view, "#experiments-empty") == @empty
      assert ids(view, "tr.cupel-experiment") == []

      {:ok, view, _} = live(viewer(conn, []), "/cupel/experiments")
      assert text(view, "#experiments-empty") == @no_scopes
      refute has_element?(view, "#experiments-dataset-filter")
      refute has_element?(view, "#experiments-next")
      refute has_element?(view, "#experiments-prev")
    end

    test "a later page that fails keeps the first page's rows", %{conn: conn} do
      ds = dataset!(scope: "exp-t1")
      experiments!(ds, 51)
      conn = viewer(conn, :all, %{repo: Cupel.Test.PagedFailingRepo})

      {:ok, view, _} = live(conn, "/cupel/experiments")
      first = ids(view, "tr.cupel-experiment")
      assert length(first) == 50

      view |> element("#experiments-next") |> render_click()
      assert has_element?(view, "#flash-error", @unavailable)
      assert ids(view, "tr.cupel-experiment") == first
      refute has_element?(view, "#experiments-empty")
    end

    test "results and compare keep their rows when a later page fails", %{conn: conn} do
      ds = dataset!(scope: "exp-t1")
      exs = examples!(ds, 51)
      a = experiment!(ds, finished_at: DateTime.utc_now())
      b = experiment!(ds, finished_at: DateTime.utc_now())

      rows = for ex <- exs, x <- [a, b], do: result(experiment_id: x, example_id: ex.id)
      {102, _} = Repo.insert_all(Result, rows)
      conn = viewer(conn, :all, %{repo: Cupel.Test.PagedFailingRepo})

      {:ok, view, _} = live(conn, "/cupel/experiments/#{a}")
      first = ids(view, "tr.cupel-result")
      assert length(first) == 50
      view |> element("#results-next") |> render_click()
      assert has_element?(view, "#flash-error", @unavailable)
      assert ids(view, "tr.cupel-result") == first

      {:ok, view, _} = live(conn, "/cupel/experiments/compare?a=#{a}&b=#{b}")
      first = ids(view, "tr.cupel-compare-row")
      assert length(first) == 50
      view |> element("#compare-next") |> render_click()
      assert has_element?(view, "#flash-error", @unavailable)
      assert ids(view, "tr.cupel-compare-row") == first
    end

    test "an experiment deleted while it is shown turns into not found", %{conn: conn} do
      ds = dataset!(scope: "exp-t1")
      [e1 | _] = examples!(ds, 2)
      x = experiment!(ds)
      result!(x, e1)

      {:ok, view, _} = live(viewer(conn, :all), "/cupel/experiments/#{x}")
      assert has_element?(view, "#experiment-status", "Running")

      Repo.delete_all(from_results(x))
      Repo.delete_all(from_experiment(x))
      send(view.pid, :refresh)

      assert text(view, "#experiment-not-found") == @not_found
      refute has_element?(view, "#flash-error")
      assert refresh_timer(view) == nil
    end

    test "a first load that fails shows only the flash, on every screen", %{conn: conn} do
      ds = dataset!(scope: "exp-t1")
      id = experiment!(ds)

      for {repo, message} <- [
            {Cupel.Test.FailingRepo, @unavailable},
            {Cupel.Test.TimeoutRepo, @timeout}
          ],
          path <- [
            "/cupel/experiments",
            "/cupel/experiments/#{id}",
            "/cupel/experiments/compare?a=#{id}&b=#{id}"
          ] do
        {:ok, view, _} = live(viewer(conn, :all, %{repo: repo}), path)

        assert has_element?(view, "#flash-error", message), "#{path} with #{inspect(repo)}"
        refute has_element?(view, "#experiments-empty")
        refute has_element?(view, "#experiment-not-found")
        refute has_element?(view, "#compare-refused")
      end
    end
  end

  # TC-1.17.4 (AC-1.17.3)
  test "result rows: ok, error, timeout and a scorer error; another scope's id", %{conn: conn} do
    ds = dataset!(scope: "exp-t1")
    [e1, e2, e3, e4] = examples!(ds, 4)
    x = experiment!(ds, finished_at: DateTime.utc_now())
    long = String.duplicate("y", 300)

    ok =
      result!(x, e1,
        output: %{"value" => long},
        scores:
          Map.merge(exact(1.0), %{
            "judge" => %{"score" => 0.75, "details" => %{"reason" => "close"}}
          })
      )

    error = result!(x, e2, status: :error, output: nil, error: ":rate_limited")
    timeout = result!(x, e3, status: :timeout, output: nil, error: "timed out after 60000 ms")

    judge_error =
      result!(x, e4, scores: %{"judge" => %{"error" => ":unparseable_judgement"}})

    other = experiment!(dataset!(scope: "exp-t2"))
    conn = viewer(conn, ["exp-t1"])

    {:ok, view, _} = live(conn, "/cupel/experiments/#{x}")

    assert ids(view, "tr.cupel-result") ==
             Enum.map([ok, error, timeout, judge_error], &"result-#{&1}")

    assert has_element?(view, "#result-#{ok} .cupel-cell-input", "question 1")
    output = text(view, "#result-#{ok} .cupel-cell-output")
    assert String.starts_with?(output, String.duplicate("y", 200))
    refute output =~ String.duplicate("y", 201)
    assert has_element?(view, "#result-#{ok} [data-scorer='exact_match']", "1.000")
    assert has_element?(view, "#result-#{ok} [data-scorer='judge']", "0.750")
    assert has_element?(view, "#result-#{ok} [data-scorer='judge']", "close")
    assert has_element?(view, "#result-#{ok} .cupel-cell-status", "OK")

    assert has_element?(view, "#result-#{error} .cupel-cell-status", "Error")
    assert has_element?(view, "#result-#{error} .cupel-cell-error", ":rate_limited")
    assert has_element?(view, "#result-#{timeout} .cupel-cell-status", "Timeout")
    assert has_element?(view, "#result-#{timeout} .cupel-cell-error", "timed out after 60000 ms")

    assert has_element?(
             view,
             "#result-#{judge_error} [data-scorer='judge']",
             ":unparseable_judgement"
           )

    {:ok, view, _} = live(conn, "/cupel/experiments/#{other}")
    assert text(view, "#experiment-not-found") == @not_found
    refute has_element?(view, "#experiment-summary")

    {:ok, view, _} = live(conn, "/cupel/experiments/nope")
    assert text(view, "#experiment-not-found") == @not_found
  end

  # TC-1.17.5 (AC-1.17.4, AC-1.17.1)
  test "the summary is over all results, not the loaded page", %{conn: conn} do
    ds = dataset!(scope: "exp-t1")
    exs = examples!(ds, 60)
    x = experiment!(ds, finished_at: DateTime.utc_now())

    rows =
      exs
      |> Enum.with_index()
      |> Enum.map(fn
        {ex, i} when i < 55 ->
          result(
            experiment_id: x,
            example_id: ex.id,
            scores: exact(if(rem(i, 2) == 0, do: 1.0, else: 0.0))
          )

        {ex, i} when i < 58 ->
          result(experiment_id: x, example_id: ex.id, status: :error, output: nil, error: "e")

        {ex, _} ->
          result(experiment_id: x, example_id: ex.id, status: :timeout, output: nil, error: "t")
      end)

    {60, _} = Repo.insert_all(Result, rows)
    conn = viewer(conn, ["exp-t1"])

    {:ok, view, _} = live(conn, "/cupel/experiments/#{x}")
    summary = text(view, "#experiment-summary")
    assert has_element?(view, "#experiment-summary [data-scorer='exact_match']", "0.509")
    assert has_element?(view, "#experiment-summary [data-scorer='exact_match']", "55")
    assert has_element?(view, "#summary-errors", "3")
    assert has_element?(view, "#summary-timeouts", "2")
    assert length(ids(view, "tr.cupel-result")) == 50

    {:ok, view, _} = live(conn, "/cupel/experiments/#{x}?page=9")
    assert page(view) == 2
    assert length(ids(view, "tr.cupel-result")) == 10
    assert text(view, "#experiment-summary") == summary
  end

  # TC-1.17.6 (AC-1.17.5)
  test "Running, Stopped and Finished, with a refresh tick sent directly", %{conn: conn} do
    ds = dataset!(scope: "exp-t1")
    [e1, e2, _e3] = examples!(ds, 3)
    running = experiment!(ds, started_at: ago(30))
    result!(running, e1)
    stopped = experiment!(ds, started_at: ago(900))
    result!(stopped, e1, inserted_at: ago(360))
    conn = viewer(conn, ["exp-t1"])

    {:ok, view, _} = live(conn, "/cupel/experiments/#{running}")
    assert text(view, "#experiment-status") == "Running: 1 of 3 examples"
    assert is_reference(refresh_timer(view))

    second = result!(running, e2)
    send(view.pid, :refresh)
    assert text(view, "#experiment-status") == "Running: 2 of 3 examples"
    assert has_element?(view, "#result-#{second}")

    Repo.update_all(from_experiment(running), set: [finished_at: DateTime.utc_now()])
    send(view.pid, :refresh)
    assert text(view, "#experiment-status") == "Finished: 3 examples"
    assert refresh_timer(view) == nil

    {:ok, view, _} = live(conn, "/cupel/experiments/#{stopped}")

    assert text(view, "#experiment-status") ==
             "Stopped at 1 of 3 examples. Run the same command again to finish it."

    assert refresh_timer(view) == nil
  end

  defp refresh_timer(view), do: :sys.get_state(view.pid).socket.assigns.refresh_timer

  defp from_experiment(id) do
    import Ecto.Query, only: [from: 2]
    from(x in Experiment, where: x.id == ^id)
  end

  defp from_results(id) do
    import Ecto.Query, only: [from: 2]
    from(r in Result, where: r.experiment_id == ^id)
  end

  # TC-1.17.7 (AC-1.17.6, AC-1.17.1)
  describe "compare" do
    setup do
      ds = dataset!(scope: "exp-t1")
      [e1, e2, e3] = examples!(ds, 3)
      a = experiment!(ds, name: "a", finished_at: DateTime.utc_now())
      b = experiment!(ds, name: "b", finished_at: DateTime.utc_now())
      result!(a, e1, scores: exact(1.0))
      result!(a, e2, scores: exact(0.0))
      result!(a, e3, scores: exact(1.0))
      result!(b, e1, scores: exact(1.0))
      result!(b, e2, scores: exact(1.0))
      result!(b, e3, status: :error, output: nil, error: "boom")
      c = experiment!(dataset!(scope: "exp-t1"), name: "c")
      %{a: a, b: b, c: c, exs: [e1, e2, e3]}
    end

    test "two experiments of one dataset side by side", %{conn: conn} = ctx do
      %{a: a, b: b, c: c, exs: [e1, e2, e3]} = ctx
      conn = viewer(conn, ["exp-t1"])

      {:ok, view, _} = live(conn, "/cupel/experiments/#{a}")
      assert has_element?(view, "#compare-with option[value='#{b}']")
      refute has_element?(view, "#compare-with option[value='#{c}']")
      refute has_element?(view, "#compare-with option[value='#{a}']")
      refute has_element?(view, "#compare-none")

      view |> form("#compare-with", %{b: b}) |> render_submit()
      path = "/cupel/experiments/compare?a=#{a}&b=#{b}"
      assert_redirect(view, path)

      {:ok, view, _} = live(conn, path)
      assert ids(view, "tr.cupel-compare-row") == Enum.map([e1, e2, e3], &"compare-row-#{&1.id}")

      cells = fn id, kind -> text(view, "#compare-row-#{id} .cupel-compare-#{kind}") end

      assert {cells.(e2.id, "a"), cells.(e2.id, "b"), cells.(e2.id, "diff")} ==
               {"0.000", "1.000", "+1.000"}

      assert {cells.(e3.id, "a"), cells.(e3.id, "b"), cells.(e3.id, "diff")} ==
               {"1.000", "Error", "—"}

      assert has_element?(view, "#compare-row-#{e2.id} .cupel-compare-diff.cupel-diff-up")

      means = fn kind -> text(view, "#compare-means .cupel-compare-#{kind}") end
      assert {means.("a"), means.("b"), means.("diff")} == {"0.667", "1.000", "+0.333"}

      # The server always renders both; CSS picks one by width.
      assert text(view, "#compare-desktop-only") == @desktop_only

      {:ok, view, _} = live(conn, "/cupel/experiments/#{c}")
      assert text(view, "#compare-none") == @compare_none
      refute has_element?(view, "#compare-with")

      {:ok, view, _} = live(conn, "#{path}&page=5")
      assert page(view) == 1
      assert length(ids(view, "tr.cupel-compare-row")) == 3
    end

    test "a missing result reads as a dash", %{conn: conn} = ctx do
      %{a: a, exs: [e1 | _]} = ctx
      ds_id = Repo.get!(Experiment, a).dataset_id
      d = Repo.get!(Cupel.Dataset, ds_id)
      partial = experiment!(d, name: "partial")
      result!(partial, e1, scores: exact(0.5))

      {:ok, view, _} =
        live(viewer(conn, ["exp-t1"]), "/cupel/experiments/compare?a=#{a}&b=#{partial}")

      row2 = Enum.at(ids(view, "tr.cupel-compare-row"), 1)
      assert text(view, "##{row2} .cupel-compare-b") == "—"
      assert text(view, "#compare-row-#{e1.id} .cupel-compare-diff") == "-0.500"
      assert has_element?(view, "#compare-row-#{e1.id} .cupel-compare-diff.cupel-diff-down")
    end
  end

  # TC-1.17.8 (AC-1.17.7)
  test "compare refuses two datasets, an unknown id and another scope's id", %{conn: conn} do
    a = experiment!(dataset!(scope: "exp-t1"))
    c = experiment!(dataset!(scope: "exp-t1"))
    x = experiment!(dataset!(scope: "exp-t2"))
    conn = viewer(conn, ["exp-t1"])

    {:ok, view, _} = live(conn, "/cupel/experiments/compare?a=#{a}&b=#{c}")
    assert text(view, "#compare-refused") == @refused
    assert ids(view, "tr.cupel-compare-row") == []

    for b <- ["999999", "#{x}", "nope"] do
      {:ok, view, _} = live(conn, "/cupel/experiments/compare?a=#{a}&b=#{b}")
      assert text(view, "#experiment-not-found") == @not_found
      refute has_element?(view, "#compare-refused")
    end
  end

  test "the navigation links to the experiments list", %{conn: conn} do
    {:ok, view, _} = live(viewer(conn, :all), "/cupel")
    assert has_element?(view, "a#cupel-nav-experiments[href='/cupel/experiments']")

    {:ok, view, _} = live(viewer(conn, :all), "/cupel/experiments")
    assert has_element?(view, "#cupel-nav-experiments[aria-current='page']")
  end
end
