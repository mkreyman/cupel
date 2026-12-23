defmodule Cupel.Web.DatasetLiveTest do
  use Cupel.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Cupel.{Datasets, Store}

  @no_examples ~s(This dataset has no examples yet. Add one from a span with "Add to dataset" on a trace.)
  @not_found "This dataset does not exist, or it is outside the scopes you can see."
  @confirm "Delete this example? Its results in past experiments are deleted too."
  @already_deleted "That example was already deleted."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @timeout "Cupel could not load this page in time. Try again in a moment."

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp dataset!(attrs) do
    {:ok, dataset} = Datasets.create_dataset(dataset(attrs), config: config())
    dataset
  end

  defp example!(dataset, attrs \\ []) do
    {:ok, example} = Datasets.add_example(dataset, example(attrs), config: config())
    example
  end

  defp path(dataset), do: "/cupel/datasets/#{dataset.id}"

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tr.cupel-example")
    |> LazyHTML.attribute("id")
  end

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  # TC-1.16.4 (AC-1.16.2)
  test "50 examples oldest first, cut cells, From trace, other scope and unknown ids",
       %{conn: conn} do
    t1 = dataset!(scope: "live-t1", name: "tickets")
    t2 = dataset!(scope: "live-t2", name: "hidden")
    example!(t2)

    [span] = [span(scope: "live-t1", name: "create_ticket", input: %{"title" => "Printer"})]
    {:ok, _} = Store.insert_all([span], config: config())

    {:ok, copied, :created} =
      Datasets.copy_span_to_dataset(t1.id, span.trace_id, span.span_id, config: config())

    long = example!(t1, input: %{"text" => String.duplicate("x", 500)})
    rest = for _ <- 1..49, do: example!(t1)

    conn = viewer(conn, ["live-t1"])
    {:ok, view, _} = live(conn, path(t1))

    ids = Enum.map([copied, long | rest], &"example-#{&1.id}")
    assert row_ids(view) == Enum.take(ids, 50)

    cut = text(view, "#example-#{long.id} .cupel-cell-input")
    assert String.length(cut) == 201
    assert String.ends_with?(cut, "…")
    assert String.starts_with?(cut, ~s({"text":"xxx))

    assert text(view, "#example-#{copied.id} .cupel-cell-input") == ~s({"title":"Printer"})

    assert has_element?(
             view,
             "#example-#{copied.id} a[href='/cupel/traces/#{span.trace_id}?span=#{span.span_id}']",
             "From trace"
           )

    refute has_element?(view, "#example-#{long.id} a", "From trace")
    assert has_element?(view, "#dataset-example-count", "51")

    for id <- [t2.id, 999_999] do
      {:ok, view, _} = live(conn, "/cupel/datasets/#{id}")
      assert text(view, "#dataset-not-found") == @not_found
      assert row_ids(view) == []
      refute has_element?(view, "#examples-empty")
      refute render(view) =~ "hidden"
    end

    {:ok, view, _} = live(conn, "/cupel/datasets/abc")
    assert text(view, "#dataset-not-found") == @not_found

    # A page past the end moves to the last page (LiveView 1.2 applies the patch inside the
    # mount, as TC-1.11.6 found, so there is no redirect to follow).
    {:ok, view, _} = live(conn, path(t1) <> "?page=9")
    assert :sys.get_state(view.pid).socket.assigns.page == 2
    assert row_ids(view) == [List.last(ids)]
    refute has_element?(view, "#examples-empty")
  end

  # TC-1.16.4 (AC-1.16.2): the expected value is unwrapped and cut as well.
  test "expected shows the unwrapped value", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    example = example!(dataset, expected: %{"value" => "Ticket T-1 is open."})

    {:ok, view, _} = live(viewer(conn, :all), path(dataset))
    assert text(view, "#example-#{example.id} .cupel-cell-expected") == ~s("Ticket T-1 is open.")
  end

  # AC-1.16.2 (technical note): example values are text, never HTML.
  test "markup in an example is escaped", %{conn: conn} do
    dataset = dataset!(scope: "live-t1", name: "<b>x</b>")
    example = example!(dataset, input: %{"q" => "<script>alert(1)</script>"})

    {:ok, view, _} = live(viewer(conn, :all), path(dataset))

    main = view |> element("#cupel-main") |> render() |> LazyHTML.from_fragment()
    assert main |> LazyHTML.query("script") |> Enum.count() == 0
    assert main |> LazyHTML.query("#cupel-main b") |> Enum.count() == 0
    assert text(view, "#example-#{example.id} .cupel-cell-input") =~ "<script>alert(1)</script>"
  end

  # AC-1.16.2: a dataset deleted while its page is open is not found on the next load,
  # whether that load is a page change or the reload after a delete.
  test "a dataset deleted while its page is open shows the not-found state", %{conn: conn} do
    for reload <- [:patch, :delete] do
      dataset = dataset!(scope: "live-t1")
      example = example!(dataset)
      {:ok, view, _} = live(viewer(conn, :all), path(dataset))
      assert has_element?(view, "#example-#{example.id}")

      Repo.delete_all(from(d in Cupel.Dataset, where: d.id == ^dataset.id))

      case reload do
        :patch -> render_patch(view, path(dataset) <> "?page=2")
        :delete -> view |> element("#delete-example-#{example.id}") |> render_click()
      end

      assert text(view, "#dataset-not-found") == @not_found
      refute has_element?(view, "#examples-empty")
      refute has_element?(view, "#example-#{example.id}")
      refute has_element?(view, "#run-experiment")
    end
  end

  # TC-1.16.3 (AC-1.16.2)
  test "a dataset with no examples shows the defaults string", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    {:ok, view, _} = live(viewer(conn, :all), path(dataset))

    assert text(view, "#examples-empty") == @no_examples
    refute has_element?(view, "#dataset-not-found")
  end

  # TC-1.16.3 (AC-1.16.2): a viewer with no scopes gets the not-found page with no call.
  test "a viewer with no scopes gets the not-found page", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    {:ok, view, _} = live(viewer(conn, [], %{repo: Cupel.Test.FailingRepo}), path(dataset))

    assert text(view, "#dataset-not-found") == @not_found
    refute has_element?(view, "#flash-error")
  end

  # TC-1.16.5 (AC-1.16.3)
  test "delete, then a stale delete and another scope's example delete nothing",
       %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    [first, second] = [example!(dataset), example!(dataset)]
    hidden = dataset!(scope: "live-t2")
    hidden_example = example!(hidden)

    {:ok, view1, _} = live(viewer(conn, :all), path(dataset))
    {:ok, view2, _} = live(viewer(conn, :all), path(dataset))
    {:ok, view3, _} = live(viewer(conn, ["live-t1"]), path(dataset))

    assert has_element?(view1, "#delete-example-#{first.id}[data-confirm='#{@confirm}']")

    view1 |> element("#delete-example-#{first.id}") |> render_click()
    refute has_element?(view1, "#example-#{first.id}")
    assert has_element?(view1, "#example-#{second.id}")
    assert has_element?(view1, "#dataset-example-count", "1")
    refute has_element?(view1, "#flash-info")

    view2 |> element("#delete-example-#{first.id}") |> render_click()
    assert text(view2, "#flash-info") == @already_deleted
    refute has_element?(view2, "#example-#{first.id}")

    render_click(view3, "delete-example", %{"id" => hidden_example.id})
    assert text(view3, "#flash-info") == @already_deleted
    assert {:ok, 1} = Datasets.count_examples(hidden.id, config: config())
    assert {:ok, 1} = Datasets.count_examples(dataset.id, config: config())

    render_click(view3, "delete-example", %{"id" => "not-an-id"})
    assert text(view3, "#flash-info") == @already_deleted
  end

  # AC-1.16.2, AC-1.16.3: deleting the last example of the last page moves to the page before.
  test "deleting the only row of the last page moves to the page before", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    examples = for _ <- 1..51, do: example!(dataset)

    {:ok, view, _} = live(viewer(conn, :all), path(dataset) <> "?page=2")
    last = List.last(examples)
    assert row_ids(view) == ["example-#{last.id}"]

    view |> element("#delete-example-#{last.id}") |> render_click()
    assert_patch(view, path(dataset))
    assert length(row_ids(view)) == 50
    refute has_element?(view, "#examples-empty")
  end

  # TC-1.16.6 (AC-1.16.4)
  test "the run-experiment panel carries this dataset's scope and name", %{conn: conn} do
    scoped = dataset!(scope: "live-t1", name: "tickets")
    unscoped = dataset!(scope: nil, name: "tickets")

    for {dataset, line} <- [
          {scoped,
           ~s(use Cupel.Eval, dataset: {"live-t1", "tickets"}, scorers: [Cupel.Scorers.ExactMatch])},
          {unscoped, ~s(use Cupel.Eval, dataset: "tickets", scorers: [Cupel.Scorers.ExactMatch])}
        ] do
      {:ok, view, _} = live(viewer(conn, :all), path(dataset))
      refute has_element?(view, "#run-experiment-panel")

      view |> element("#run-experiment") |> render_click()

      assert text(view, "#run-experiment-dataset-line") == line
      assert has_element?(view, "#copy-dataset-line[phx-hook='CupelCopy']")
      assert has_element?(view, "#copy-dataset-line[data-copy='#{line}']")
      assert text(view, "#run-experiment-command") == "mix cupel.eval MyApp.SomeEval"
      assert has_element?(view, "#copy-command[data-copy='mix cupel.eval MyApp.SomeEval']")
      assert has_element?(view, "#copy-command[data-copied='Copied']")

      assert has_element?(
               view,
               "#copy-command[data-copy-failed='Copy failed. Select the text and copy it by hand.']"
             )
    end
  end

  # TC-1.16.8 (AC-1.16.7)
  test "a failing later page keeps the rows", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    [a, b] = [example!(dataset), example!(dataset)]

    conn = viewer(conn, :all, %{repo: Cupel.Test.PagedFailingRepo})
    {:ok, view, _} = live(conn, path(dataset))
    assert row_ids(view) == ["example-#{a.id}", "example-#{b.id}"]

    render_patch(view, path(dataset) <> "?page=2")

    assert text(view, "#flash-error") == @unavailable
    assert row_ids(view) == ["example-#{a.id}", "example-#{b.id}"]
    refute has_element?(view, "#examples-empty")
  end

  # TC-1.16.8 (AC-1.16.7)
  test "a failing first load shows only the flash", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    example!(dataset)

    for {repo, message} <- [
          {Cupel.Test.FailingRepo, @unavailable},
          {Cupel.Test.TimeoutRepo, @timeout}
        ] do
      {:ok, view, _} = live(viewer(conn, :all, %{repo: repo}), path(dataset))

      assert text(view, "#flash-error") == message
      refute has_element?(view, "#examples-empty")
      refute has_element?(view, "#dataset-not-found")
      refute has_element?(view, "#examples")
      refute has_element?(view, "#run-experiment")
    end
  end

  # AC-1.16.7: a delete that cannot reach the database keeps the rows and says so.
  test "a delete that fails keeps the rows", %{conn: conn} do
    dataset = dataset!(scope: "live-t1")
    example = example!(dataset)

    conn = viewer(conn, :all, %{repo: Cupel.Test.WriteFailingRepo})
    {:ok, view, _} = live(conn, path(dataset))

    view |> element("#delete-example-#{example.id}") |> render_click()

    assert text(view, "#flash-error") == @unavailable
    assert has_element?(view, "#example-#{example.id}")
    assert {:ok, 1} = Datasets.count_examples(dataset.id, config: config())
  end
end
