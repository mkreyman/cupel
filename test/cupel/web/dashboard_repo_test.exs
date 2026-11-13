defmodule Cupel.Web.DashboardRepoTest do
  # Hardening #11 item 21: a mount's `dashboard_repo:` (a read replica) takes every
  # dashboard read; the two writes (delete an example, add a span to a dataset) still go to
  # the instance's own repo.
  use Cupel.ConnCase, async: true

  alias Cupel.{Datasets, Router, Store}

  defp viewer(conn), do: viewer_conn(conn, %{"can_view" => true, "scopes" => :all})

  defp drain_reads(acc \\ []) do
    receive do
      {:replica_read, fun} -> drain_reads([fun | acc])
    after
      0 -> acc
    end
  end

  setup do
    [span] = trace(spans: 1, scope: "acme")
    assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
    {:ok, dataset} = Datasets.create_dataset(dataset(scope: "acme"), config: config())
    {:ok, example} = Datasets.add_example(dataset, example([]), config: config())
    %{span: span, dataset: dataset, example: example}
  end

  test "every page reads through the replica", %{conn: conn} = ctx do
    for path <- [
          "/cupel-replica",
          "/cupel-replica/traces/#{ctx.span.trace_id}",
          "/cupel-replica/datasets",
          "/cupel-replica/datasets/#{ctx.dataset.id}",
          "/cupel-replica/experiments"
        ] do
      {:ok, _view, _} = conn |> viewer() |> live(path)
      assert drain_reads() != [], "#{path} read nothing from the replica"
    end
  end

  test "a mount without the option never touches it", %{conn: conn} do
    {:ok, _view, _} = conn |> viewer() |> live("/cupel")
    assert drain_reads() == []
  end

  test "deleting an example writes to the instance's repo", %{conn: conn} = ctx do
    {:ok, view, _} = conn |> viewer() |> live("/cupel-replica/datasets/#{ctx.dataset.id}")
    view |> element("#delete-example-#{ctx.example.id}") |> render_click()
    assert {:ok, 0} = Datasets.count_examples(ctx.dataset.id, config: config())
  end

  test "adding a span to a dataset writes to the instance's repo", %{conn: conn} = ctx do
    {:ok, view, _} = conn |> viewer() |> live("/cupel-replica/traces/#{ctx.span.trace_id}")
    view |> element("#add-to-dataset") |> render_click()

    view
    |> form("#add-to-dataset-form", add: %{dataset: to_string(ctx.dataset.id)})
    |> render_submit()

    assert {:ok, 2} = Datasets.count_examples(ctx.dataset.id, config: config())
  end

  test "the option is validated when the router compiles" do
    assert_raise ArgumentError, ~r/:dashboard_repo must be a module/, fn ->
      Router.__options__([dashboard_repo: "Repo"], :prod)
    end

    # Hardening #12 review 7: booleans and plain atoms are atoms too, and used to compile.
    for bad <- [true, false, :repo] do
      assert_raise ArgumentError, ~r/:dashboard_repo must be a module name/, fn ->
        Router.__options__([dashboard_repo: bad], :prod)
      end
    end

    assert {_, _, _, %{dashboard_repo: nil}} = Router.__options__([dashboard_repo: nil], :prod)

    assert {_, _, _, %{dashboard_repo: Cupel.Test.Repo}} =
             Router.__options__([dashboard_repo: Cupel.Test.Repo], :prod)
  end
end
