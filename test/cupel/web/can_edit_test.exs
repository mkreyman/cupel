defmodule Cupel.Web.CanEditTest do
  # Hardening #11 item 22: the resolver's optional can_edit?/1 (default: can_view?/1, so a
  # resolver without it behaves as before) decides who may change datasets: delete an
  # example, add a span to a dataset on the dashboard, and the MCP add_span_to_dataset tool.
  # It is decided with the rest of the access decision and kept in the signed session.
  use Cupel.ConnCase, async: true

  alias Cupel.{Datasets, Store}
  alias Cupel.Web.Auth

  @read_only "Your access to Cupel lets you view datasets but not change them."

  defp viewer(conn, attrs),
    do: viewer_conn(conn, Map.merge(%{"can_view" => true, "scopes" => :all}, attrs))

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  setup do
    {:ok, dataset} = Datasets.create_dataset(dataset(scope: "acme"), config: config())
    {:ok, example} = Datasets.add_example(dataset, example([]), config: config())
    [span] = trace(spans: 1, scope: "acme")
    assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
    %{dataset: dataset, example: example, span: span}
  end

  describe "the access decision" do
    defp check(conn, resolver) do
      {_, _, _, access} =
        Cupel.Router.__options__(
          [resolver: resolver, config: {Cupel.Test.DashboardConfig, :build, []}],
          :prod,
          "/cupel"
        )

      Auth.check(conn, access)
    end

    test "carries can_edit from the resolver, or can_view? when it has none" do
      for {viewer, resolver, edit?} <- [
            {%{"can_edit" => true}, Cupel.Test.EditResolver, true},
            {%{"can_edit" => false}, Cupel.Test.EditResolver, false},
            {%{}, Cupel.Test.Resolver, true}
          ] do
        conn = viewer(build_conn(), viewer) |> Plug.Test.init_test_session(%{}) |> fetch_session()
        assert %{"allowed" => true, "can_edit" => ^edit?} = check(conn, resolver)
      end
    end

    test "a can_edit? that raises or answers a non-boolean denies edit only, with telemetry" do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cupel, :resolver, :error],
        fn _, _, meta, _ -> send(parent, {:resolver_error, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      for viewer <- [%{"edit_raise" => true}, %{"can_edit" => "yes"}] do
        conn = viewer(build_conn(), viewer) |> fetch_session()

        assert %{"allowed" => true, "can_edit" => false, "scopes" => :all} =
                 check(conn, Cupel.Test.EditResolver)

        assert_receive {:resolver_error, %{callback: :can_edit?}}
      end
    end

    test "a refusal never carries edit" do
      conn =
        viewer_conn(build_conn(), %{"can_view" => false, "can_edit" => true}) |> fetch_session()

      assert %{"allowed" => false, "can_edit" => false} = check(conn, Cupel.Test.EditResolver)
    end
  end

  describe "the dataset page" do
    test "an editor sees Delete; a read-only viewer sees the note and cannot delete",
         %{conn: conn} = ctx do
      path = "/cupel-edit/datasets/#{ctx.dataset.id}"

      {:ok, view, _} = live(viewer(conn, %{"can_edit" => true}), path)
      assert has_element?(view, "#delete-example-#{ctx.example.id}")
      refute has_element?(view, "#read-only-note")

      {:ok, view, _} = live(viewer(build_conn(), %{"can_edit" => false}), path)
      refute has_element?(view, "#delete-example-#{ctx.example.id}")
      assert text(view, "#read-only-note") == @read_only

      # A forged event deletes nothing.
      render_hook(view, "delete-example", %{"id" => to_string(ctx.example.id)})
      assert text(view, "#flash-error") == @read_only
      assert {:ok, 1} = Datasets.count_examples(ctx.dataset.id, config: config())
    end

    test "a resolver without can_edit? keeps Delete for every viewer", %{conn: conn} = ctx do
      {:ok, view, _} = live(viewer(conn, %{}), "/cupel/datasets/#{ctx.dataset.id}")
      assert has_element?(view, "#delete-example-#{ctx.example.id}")
    end
  end

  describe "the trace detail page" do
    test "a read-only viewer gets no Add to dataset and cannot add", %{conn: conn} = ctx do
      path = "/cupel-edit/traces/#{ctx.span.trace_id}"

      {:ok, view, _} = live(viewer(conn, %{"can_edit" => true}), path)
      assert has_element?(view, "#add-to-dataset")

      {:ok, view, _} = live(viewer(build_conn(), %{"can_edit" => false}), path)
      refute has_element?(view, "#add-to-dataset")
      assert text(view, "#read-only-note") == @read_only

      for {event, params} <- [
            {"add-to-dataset", %{}},
            {"add-to-dataset-submit", %{"add" => %{"dataset" => "new", "name" => "sneaky"}}}
          ] do
        render_hook(view, event, params)
        assert text(view, "#flash-error") == @read_only
      end

      refute has_element?(view, "#add-to-dataset-form")
      assert {:ok, 1} = Datasets.count_datasets(config: config())
    end
  end

  describe "the MCP add_span_to_dataset tool" do
    defp call_add(conn, span, dataset_id) do
      message = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "add_span_to_dataset",
          "arguments" => %{
            "trace_id" => span.trace_id,
            "span_id" => span.span_id,
            "dataset_id" => dataset_id
          }
        }
      }

      %{"result" => %{"content" => [%{"text" => text}], "isError" => error?}} =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/mcp-edit", Jason.encode!(message))
        |> json_response(200)

      {error?, text}
    end

    test "a read-only viewer is refused and nothing is written", %{conn: conn} = ctx do
      assert {true, @read_only} =
               conn |> viewer(%{"can_edit" => false}) |> call_add(ctx.span, ctx.dataset.id)

      assert {:ok, 1} = Datasets.count_examples(ctx.dataset.id, config: config())

      assert {false, _} =
               build_conn() |> viewer(%{"can_edit" => true}) |> call_add(ctx.span, ctx.dataset.id)

      assert {:ok, 2} = Datasets.count_examples(ctx.dataset.id, config: config())
    end
  end
end
