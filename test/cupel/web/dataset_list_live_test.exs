defmodule Cupel.Web.DatasetListLiveTest do
  use Cupel.ConnCase, async: true

  alias Cupel.Datasets
  alias Cupel.Web.Format

  @no_datasets ~s(No datasets yet. Open a trace, select a span and choose "Add to dataset".)
  @no_scopes "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @timeout "Cupel could not load this page in time. Try again in a moment."

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp dataset!(attrs) do
    {:ok, dataset} = Datasets.create_dataset(dataset(attrs), config: config())
    dataset
  end

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tr.cupel-dataset")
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

  # TC-1.16.2 (AC-1.16.1)
  test "50 per page, the viewer's scopes only, a page past the end moves to the last",
       %{conn: conn} do
    t1 = for i <- 1..51, do: dataset!(scope: "list-t1", name: "t1-#{i}")
    other = dataset!(scope: "list-t2", name: "other")
    conn = viewer(conn, ["list-t1"])

    {:ok, view, _} = live(conn, "/cupel/datasets")
    # Newest first.
    newest = t1 |> Enum.reverse() |> Enum.take(50) |> Enum.map(&"dataset-#{&1.id}")
    assert row_ids(view) == newest
    refute has_element?(view, "#dataset-#{other.id}")
    assert has_element?(view, "#datasets-prev[disabled]")
    refute has_element?(view, "#datasets-next[disabled]")

    view |> element("#datasets-next") |> render_click()
    assert_patch(view, "/cupel/datasets?page=2")
    assert row_ids(view) == ["dataset-#{hd(t1).id}"]
    refute has_element?(view, "#dataset-#{other.id}")
    assert has_element?(view, "#datasets-next[disabled]")

    view |> element("#datasets-prev") |> render_click()
    assert_patch(view, "/cupel/datasets")

    # LiveView 1.2 applies a push_patch from the first handle_params inside the mount, so
    # the view arrives on page 2 with no redirect to follow (as TC-1.11.6 found).
    {:ok, view, html} = live(conn, "/cupel/datasets?page=9")
    assert html =~ "dataset-#{hd(t1).id}"
    assert :sys.get_state(view.pid).socket.assigns.page == 2
    assert row_ids(view) == ["dataset-#{hd(t1).id}"]
    refute has_element?(view, "#datasets-empty")
  end

  # TC-1.16.2 (AC-1.16.1): the row's fields, and the nav link.
  test "a row shows name, description, scope, example count and created date",
       %{conn: conn} do
    dataset = dataset!(scope: "list-t1", name: "tickets", description: "Printer faults")
    {:ok, _} = Datasets.add_example(dataset, example(), config: config())
    {:ok, _} = Datasets.add_example(dataset, example(), config: config())

    conn = viewer(conn, :all)
    {:ok, view, _} = live(conn, "/cupel")

    {:ok, view, _} =
      view |> element("#cupel-nav-datasets") |> render_click() |> follow_redirect(conn)

    row = "#dataset-#{dataset.id}"
    assert has_element?(view, "#{row} a[href='/cupel/datasets/#{dataset.id}']", "tickets")
    assert has_element?(view, row, "Printer faults")
    assert has_element?(view, row, "list-t1")
    assert text(view, "#{row} .cupel-cell-count") == "2"
    assert has_element?(view, row, Format.timestamp(dataset.inserted_at))
    assert has_element?(view, "#cupel-nav-datasets[aria-current='page']")
  end

  # TC-1.16.3 (AC-1.16.1)
  test "no datasets shows the defaults string and no pager", %{conn: conn} do
    {:ok, view, _} = live(viewer(conn, :all), "/cupel/datasets")

    assert text(view, "#datasets-empty") == @no_datasets
    refute has_element?(view, "#datasets-next")
  end

  # TC-1.16.3 (AC-1.16.1): no scope, no call. A failing repo would flash if it were called.
  test "a viewer with no scopes gets the no-scopes string and no Datasets call",
       %{conn: conn} do
    dataset!(scope: "list-t1")
    {:ok, view, _} = live(viewer(conn, [], %{repo: Cupel.Test.FailingRepo}), "/cupel/datasets")

    assert text(view, "#datasets-empty") == @no_scopes
    refute render(view) =~ "No datasets yet"
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#datasets-prev")
    refute has_element?(view, "#datasets-next")
  end

  # TC-1.16.8 (AC-1.16.7): a failing first load shows only the flash.
  test "a failing first load shows the flash and no empty state", %{conn: conn} do
    dataset!(scope: "list-t1")

    for {repo, message} <- [
          {Cupel.Test.FailingRepo, @unavailable},
          {Cupel.Test.TimeoutRepo, @timeout}
        ] do
      {:ok, view, _} = live(viewer(conn, :all, %{repo: repo}), "/cupel/datasets")

      assert text(view, "#flash-error") == message
      refute has_element?(view, "#datasets-empty")
      refute has_element?(view, "#datasets")
    end
  end

  # TC-1.16.8 (AC-1.16.7): a later page that fails keeps the rows of the last load.
  test "a failing later page keeps the last rows", %{conn: conn} do
    for i <- 1..51, do: dataset!(scope: "list-t1", name: "p-#{i}")
    conn = viewer(conn, :all, %{repo: Cupel.Test.PagedFailingRepo})

    {:ok, view, _} = live(conn, "/cupel/datasets")
    before = row_ids(view)
    assert length(before) == 50

    view |> element("#datasets-next") |> render_click()

    assert text(view, "#flash-error") == @unavailable
    assert row_ids(view) == before
    refute has_element?(view, "#datasets-empty")
  end
end
