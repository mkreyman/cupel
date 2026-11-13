defmodule Cupel.Web.AddToDatasetTest do
  # "Add to dataset" in the trace detail screen's span panel (US-1.16).
  use Cupel.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Cupel.{Datasets, Store}

  @unavailable "Cupel could not reach the database. Try again in a moment."
  @timeout "Cupel could not load this page in time. Try again in a moment."
  @span_gone "This span is no longer stored, so it cannot be added."
  @trace_changed "This span's trace changed since the page loaded. Reload the trace and try again."

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp insert!(spans) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: config())
    spans
  end

  defp dataset!(attrs) do
    {:ok, dataset} = Datasets.create_dataset(dataset(attrs), config: config())
    dataset
  end

  defp path(trace_id), do: "/cupel/traces/#{trace_id}"

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  defp options(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#add-to-dataset-form select option")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp open_form(view), do: view |> element("#add-to-dataset") |> render_click()

  defp submit(view, params),
    do: view |> form("#add-to-dataset-form", add: params) |> render_submit()

  defp count_named(scope, name) do
    Repo.aggregate(
      from(d in Cupel.Dataset, where: d.scope == ^scope and d.name == ^name),
      :count
    )
  end

  # TC-1.16.7 (AC-1.16.5, AC-1.16.6)
  test "add to an existing dataset, again, and by a duplicate new name", %{conn: conn} do
    [span] = insert!([span(scope: "t1", name: "only", input: %{"q" => "hi"})])
    a = dataset!(scope: "t1", name: "a")
    b = dataset!(scope: "t2", name: "b")

    {:ok, view, _} = live(viewer(conn, :all), path(span.trace_id))

    # No ?span: the panel's default span (the trace's only one) carries the control.
    assert has_element?(view, "#cupel-span-panel #add-to-dataset")
    refute has_element?(view, "#add-to-dataset-form")

    view |> element("#span-select-#{span.span_id}") |> render_click()
    open_form(view)
    assert has_element?(view, "#cupel-span-panel #add-to-dataset-form")
    assert "a" in options(view)
    refute "b" in options(view)
    assert "New dataset" in options(view)

    for flash <- ["Added to a.", "Already in a."] do
      submit(view, %{dataset: a.id})
      assert text(view, "#flash-info") == flash

      assert has_element?(
               view,
               "#cupel-span-panel #added-to-dataset-link[href='/cupel/datasets/#{a.id}']"
             )
    end

    # The form stays open after a submit.
    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "a"})
    assert text(view, "#flash-info") == "Already in a."

    assert has_element?(
             view,
             "#cupel-span-panel #added-to-dataset-link[href='/cupel/datasets/#{a.id}']"
           )

    assert {:ok, 1} = Datasets.count_examples(a.id, config: config())
    assert {:ok, 0} = Datasets.count_examples(b.id, config: config())
    assert count_named("t1", "a") == 1
  end

  # AC-1.16.5, AC-1.16.6: a new dataset is created in the span's effective scope, and the
  # form offers only that scope's datasets for a child whose own scope is nil.
  test "a new dataset takes the span's effective scope", %{conn: conn} do
    [root, child] = insert!(trace(spans: 2, scope: nil) |> scoped_root("t1"))
    dataset!(scope: "t1", name: "in-t1")
    dataset!(scope: nil, name: "unscoped")

    {:ok, view, _} = live(viewer(conn, ["t1"]), path(root.trace_id) <> "?span=#{child.span_id}")
    open_form(view)
    assert "in-t1" in options(view)
    refute "unscoped" in options(view)

    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "  fresh  "})
    assert text(view, "#flash-info") == "Added to fresh."

    {:ok, fresh} = Datasets.get_dataset_by_name("t1", "fresh", config: config())
    assert fresh.example_count == 1
    assert has_element?(view, "#added-to-dataset-link[href='/cupel/datasets/#{fresh.id}']")
  end

  # AC-1.16.5: an untagged trace (nil effective scope) offers the nil-scope datasets.
  test "a nil effective scope offers the nil-scope datasets", %{conn: conn} do
    [span] = insert!([span(scope: nil, name: "untagged")])
    dataset!(scope: nil, name: "unscoped")
    dataset!(scope: "t1", name: "in-t1")

    {:ok, view, _} = live(viewer(conn, :all), path(span.trace_id))
    open_form(view)
    assert "unscoped" in options(view)
    refute "in-t1" in options(view)

    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "nil-new"})
    assert text(view, "#flash-info") == "Added to nil-new."

    assert {:ok, %{scope: nil, example_count: 1}} =
             Datasets.get_dataset_by_name(nil, "nil-new", config: config())
  end

  # AC-1.16.5: the form offers at most the 50 newest datasets of the scope.
  test "the select lists at most 50 datasets, newest first", %{conn: conn} do
    [span] = insert!([span(scope: "t1")])
    datasets = for i <- 1..51, do: dataset!(scope: "t1", name: "d-#{i}")

    {:ok, view, _} = live(viewer(conn, :all), path(span.trace_id))
    open_form(view)

    names = Enum.reject(options(view), &(&1 == "New dataset"))
    assert names == datasets |> Enum.reverse() |> Enum.take(50) |> Enum.map(& &1.name)
  end

  # A selection change closes the form and drops the link of the span before.
  test "selecting another span closes the form and clears the link", %{conn: conn} do
    [root, child] = insert!(trace(spans: 2, scope: "t1"))
    a = dataset!(scope: "t1", name: "a")

    {:ok, view, _} = live(viewer(conn, :all), path(root.trace_id) <> "?span=#{root.span_id}")
    open_form(view)
    submit(view, %{dataset: a.id})
    assert has_element?(view, "#added-to-dataset-link")

    view |> element("#span-select-#{child.span_id}") |> render_click()
    refute has_element?(view, "#added-to-dataset-link")
    refute has_element?(view, "#add-to-dataset-form")

    # The button toggles the form closed again.
    open_form(view)
    assert has_element?(view, "#add-to-dataset-form")
    open_form(view)
    refute has_element?(view, "#add-to-dataset-form")
  end

  # TC-1.16.9 (AC-1.16.5, AC-1.16.8)
  test "blank name, a pruned span and a pruned root write no example", %{conn: conn} do
    c = dataset!(scope: "t1", name: "c")
    [t1_span] = insert!([span(scope: "t1", name: "t1-span")])
    [t2_root, t2_child] = insert!(trace(spans: 2, scope: nil) |> scoped_root("t1"))
    conn = viewer(conn, :all)
    {:ok, before} = Datasets.count_datasets(config: config())

    {:ok, view, _} = live(conn, path(t1_span.trace_id))
    view |> element("#span-select-#{t1_span.span_id}") |> render_click()
    open_form(view)
    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "   "})
    assert text(view, "#add-to-dataset-form #add-to-dataset-name-error") == "Enter a name."
    assert {:ok, ^before} = Datasets.count_datasets(config: config())
    refute has_element?(view, "#flash-info")

    Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^t1_span.span_id))
    submit(view, %{dataset: c.id})
    assert text(view, "#flash-error") == @span_gone
    refute has_element?(view, "#added-to-dataset-link")

    {:ok, view, _} = live(conn, path(t2_root.trace_id) <> "?span=#{t2_child.span_id}")
    open_form(view)
    assert "c" in options(view)
    Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^t2_root.span_id))
    submit(view, %{dataset: c.id})
    assert text(view, "#flash-error") == @trace_changed

    assert {:ok, 0} = Datasets.count_examples(c.id, config: config())
  end

  # G16 (AC-1.16.8: a failed copy writes nothing): a new dataset is created and the span
  # copied in one transaction, so a span or root pruned since the page loaded leaves no
  # empty new dataset behind.
  test "a new dataset whose copy fails is not kept", %{conn: conn} do
    [span] = insert!([span(scope: "t1", name: "pruned")])
    [t2_root, t2_child] = insert!(trace(spans: 2, scope: nil) |> scoped_root("t1"))
    conn = viewer(conn, :all)

    {:ok, view, _} = live(conn, path(span.trace_id))
    open_form(view)
    Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^span.span_id))
    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "never-span"})
    assert text(view, "#flash-error") == @span_gone

    assert {:error, :not_found} =
             Datasets.get_dataset_by_name("t1", "never-span", config: config())

    {:ok, view, _} = live(conn, path(t2_root.trace_id) <> "?span=#{t2_child.span_id}")
    open_form(view)
    Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^t2_root.span_id))
    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "never-root"})
    assert text(view, "#flash-error") == @trace_changed

    assert {:error, :not_found} =
             Datasets.get_dataset_by_name("t1", "never-root", config: config())

    refute has_element?(view, "#added-to-dataset-link")
  end

  # TC-1.16.8 (AC-1.16.7): a write that cannot reach the database.
  test "a failing write shows the flash and keeps the trace", %{conn: conn} do
    [span] = insert!([span(scope: "t1", name: "kept")])
    a = dataset!(scope: "t1", name: "a")

    {:ok, view, _} =
      live(viewer(conn, :all, %{repo: Cupel.Test.WriteFailingRepo}), path(span.trace_id))

    open_form(view)
    submit(view, %{dataset: a.id})

    assert text(view, "#flash-error") == @unavailable
    assert has_element?(view, "#span-name", "kept")
    assert Process.alive?(view.pid)
    refute has_element?(view, "#added-to-dataset-link")
    assert {:ok, 0} = Datasets.count_examples(a.id, config: config())

    # The new-dataset path fails the same way and creates nothing.
    view |> form("#add-to-dataset-form", add: %{dataset: "new"}) |> render_change()
    submit(view, %{dataset: "new", name: "never"})
    assert text(view, "#flash-error") == @unavailable
    assert {:error, :not_found} = Datasets.get_dataset_by_name("t1", "never", config: config())
  end

  # AC-1.16.7: opening the form against a database that times out.
  test "a form whose dataset list times out stays closed with the flash", %{conn: conn} do
    [span] = insert!([span(scope: "t1")])

    {:ok, view, _} =
      live(viewer(conn, :all, %{repo: Cupel.Test.DatasetTimeoutRepo}), path(span.trace_id))

    open_form(view)
    assert text(view, "#flash-error") == @timeout
    refute has_element?(view, "#add-to-dataset-form")
    assert has_element?(view, "#cupel-span-panel")
  end

  # A dataset id the form never offered (deleted since, another scope, or forged) adds nothing.
  test "a dataset that is gone or outside the scope adds nothing", %{conn: conn} do
    [span] = insert!([span(scope: "t1")])
    a = dataset!(scope: "t1", name: "a")
    other = dataset!(scope: "t2", name: "other")

    {:ok, view, _} = live(viewer(conn, :all), path(span.trace_id))
    open_form(view)

    render_submit(view, "add-to-dataset-submit", %{"add" => %{"dataset" => "#{other.id}"}})
    assert text(view, "#flash-error") == "That dataset no longer exists. Choose another one."

    Repo.delete_all(from(d in Cupel.Dataset, where: d.id == ^a.id))
    submit(view, %{dataset: a.id})
    assert text(view, "#flash-error") == "That dataset no longer exists. Choose another one."
    assert {:ok, 0} = Datasets.count_examples(other.id, config: config())
  end

  # The root of a trace whose children have a nil scope carries `scope`.
  defp scoped_root([root | children], scope), do: [%{root | scope: scope} | children]
end
