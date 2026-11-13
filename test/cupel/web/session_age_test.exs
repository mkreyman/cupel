defmodule Cupel.Web.SessionAgeTest do
  # G27 (US-1.10 AC-1.10.9): the resolver's decision lives in the signed LiveView session,
  # so it carries the time it was made, and a session older than :session_max_age (default
  # 3600 s) is sent back through a full page load, where the resolver runs again. Time is
  # the test's own Agent clock (Cupel.Test.Clock), passed through the session.
  use Cupel.ConnCase, async: true

  alias Cupel.{Datasets, Router, Store}
  alias Cupel.Web.Auth

  @t0 ~U[2026-11-12 10:00:00Z]

  setup %{conn: conn} do
    clock = unique_name()
    start_supervised!(%{id: clock, start: {Agent, :start_link, [fn -> @t0 end, [name: clock]]}})

    conn =
      conn
      |> viewer_conn(%{"can_view" => true, "scopes" => :all})
      |> Plug.Test.init_test_session(cupel_test_clock: clock)

    %{conn: conn, clock: clock}
  end

  defp advance(clock, seconds), do: Agent.update(clock, fn _ -> DateTime.add(@t0, seconds) end)

  # G27
  test "the page load records when the resolver decided", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/cupel")

    assert :sys.get_state(view.pid).socket.assigns.cupel_scopes == :all

    session = Router.__session__(conn, access())
    assert session["cupel_issued_at"] == DateTime.to_unix(@t0)
    assert session["cupel_session_max_age"] == 3600
    assert session["cupel_now"] == {Cupel.Test.Clock, :now, []}
  end

  # G27: a live navigation inside the max age reuses the session.
  test "a session at the max age still mounts", %{conn: conn, clock: clock} do
    {:ok, view, _html} = live(conn, "/cupel")
    advance(clock, 3600)

    assert {:ok, view, _html} = live_redirect(view, to: "/cupel/datasets")
    assert has_element?(view, "#cupel-nav-datasets[aria-current=page]")
  end

  # G27: one second past the max age, a live navigation (or a reconnect, which mounts the
  # same way) is sent through a full page load of the page it asked for.
  test "an expired session is sent back through a full page load", %{conn: conn, clock: clock} do
    {:ok, view, _html} = live(conn, "/cupel")
    advance(clock, 3601)

    assert {:error, {:redirect, %{to: "/cupel/datasets?page=2"}}} =
             live_redirect(view, to: "/cupel/datasets?page=2")
  end

  # G27: a reconnect is a mount with the same session; past the max age it reloads too.
  test "a reconnect with an expired session reloads the same path", %{conn: conn, clock: clock} do
    conn = get(conn, "/cupel/datasets")
    advance(clock, 7200)

    assert {:error, {:redirect, %{to: "/cupel/datasets"}}} = live(conn)
  end

  # G27: a patch on a page left open past the max age reloads too.
  test "a patch past the max age reloads", %{conn: conn, clock: clock} do
    {:ok, view, _html} = live(conn, "/cupel")
    advance(clock, 3601)

    assert {:error, {:redirect, %{to: "/cupel?page=2"}}} = render_patch(view, "/cupel?page=2")
  end

  # G27: a page left open past the max age writes nothing. Every event of an expired
  # session is halted before its handler runs, and the page reloads in full.
  describe "events of an expired session" do
    test "add to dataset writes nothing and reloads the trace", %{conn: conn, clock: clock} do
      span = span(scope: "t1", name: "only", input: %{"q" => "hi"})
      assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
      {:ok, dataset} = Datasets.create_dataset(dataset(scope: "t1", name: "a"), config: config())
      path = "/cupel/traces/#{span.trace_id}"

      {:ok, view, _} = live(conn, path)
      view |> element("#add-to-dataset") |> render_click()
      advance(clock, 3601)

      assert {:error, {:redirect, %{to: ^path}}} =
               view
               |> form("#add-to-dataset-form", add: %{dataset: dataset.id})
               |> render_submit()

      assert {:ok, 0} = Datasets.count_examples(dataset.id, config: config())
    end

    test "a new dataset by name is not created", %{conn: conn, clock: clock} do
      span = span(scope: "t1", name: "only")
      assert {:ok, %{invalid: 0}} = Store.insert_all([span], config: config())
      path = "/cupel/traces/#{span.trace_id}"

      {:ok, view, _} = live(conn, path)
      view |> element("#add-to-dataset") |> render_click()
      advance(clock, 3601)

      assert {:error, {:redirect, %{to: ^path}}} =
               render_submit(view, "add-to-dataset-submit", %{
                 "add" => %{"dataset" => "new", "name" => "fresh-set"}
               })

      assert Repo.aggregate(Cupel.Dataset, :count) == 0
    end

    test "delete example deletes nothing and reloads the dataset", %{conn: conn, clock: clock} do
      {:ok, dataset} = Datasets.create_dataset(dataset(scope: "t1", name: "a"), config: config())
      {:ok, example} = Datasets.add_example(dataset, example([]), config: config())
      path = "/cupel/datasets/#{dataset.id}?page=1"

      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#delete-example-#{example.id}")
      advance(clock, 3601)

      assert {:error, {:redirect, %{to: ^path}}} =
               view |> element("#delete-example-#{example.id}") |> render_click()

      assert {:ok, 1} = Datasets.count_examples(dataset.id, config: config())
    end

    test "inside the max age the same delete runs", %{conn: conn, clock: clock} do
      {:ok, dataset} = Datasets.create_dataset(dataset(scope: "t1", name: "a"), config: config())
      {:ok, example} = Datasets.add_example(dataset, example([]), config: config())

      {:ok, view, _} = live(conn, "/cupel/datasets/#{dataset.id}")
      advance(clock, 3600)

      view |> element("#delete-example-#{example.id}") |> render_click()
      assert {:ok, 0} = Datasets.count_examples(dataset.id, config: config())
    end
  end

  # G27: the experiment page re-reads results on a :refresh tick, a read path with no
  # event; an expired session reloads instead of loading new rows.
  describe "live refresh of an expired session" do
    defp running_experiment do
      {:ok, ds} = Datasets.create_dataset(dataset(scope: "t1", name: "a"), config: config())

      [e1, e2] =
        for i <- 1..2 do
          {:ok, ex} = Datasets.add_example(ds, example(input: %{"q" => "#{i}"}), config: config())
          ex
        end

      row = experiment(dataset_id: ds.id, scope: ds.scope, started_at: DateTime.utc_now())
      {1, [%{id: id}]} = Repo.insert_all(Cupel.Experiment, [row], returning: [:id])
      result!(id, e1)
      {id, e2}
    end

    defp result!(experiment_id, example) do
      row = result(experiment_id: experiment_id, example_id: example.id)
      {1, [%{id: id}]} = Repo.insert_all(Cupel.Result, [row], returning: [:id])
      id
    end

    test "a :refresh tick past the max age reloads the page", %{conn: conn, clock: clock} do
      {id, e2} = running_experiment()
      path = "/cupel/experiments/#{id}"

      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#experiment-status", "Running: 1 of 2 examples")

      result!(id, e2)
      advance(clock, 3601)
      send(view.pid, :refresh)

      # The view redirects to its own URL with a full page load; a fresh view would stay
      # and render "Running: 2 of 2 examples" (the next test).
      assert_redirect(view, path)
    end

    test "inside the max age the tick loads the new row", %{conn: conn, clock: clock} do
      {id, e2} = running_experiment()
      {:ok, view, _} = live(conn, "/cupel/experiments/#{id}")

      second = result!(id, e2)
      advance(clock, 3600)
      send(view.pid, :refresh)

      assert has_element?(view, "#result-#{second}")
      assert has_element?(view, "#experiment-status", "Running: 2 of 2 examples")
    end
  end

  # G27: fresh?/1 against a fixed clock, including sessions that lack the new keys.
  test "a session is fresh up to its max age, and never without an issue time" do
    session = %{
      "cupel_issued_at" => DateTime.to_unix(@t0) - 3601,
      "cupel_session_max_age" => 3600,
      "cupel_now" => {__MODULE__, :at_t0, []}
    }

    refute Auth.fresh?(session)
    assert Auth.fresh?(%{session | "cupel_issued_at" => DateTime.to_unix(@t0) - 3600})
    # A node whose clock is behind the one that issued the session does not reload it.
    assert Auth.fresh?(%{session | "cupel_issued_at" => DateTime.to_unix(@t0) + 30})

    # Hardening #11 item 24: up to 300 s of skew is tolerated; a session minted by a clock
    # hours ahead would otherwise stay fresh for those hours plus the max age.
    assert Auth.fresh?(%{session | "cupel_issued_at" => DateTime.to_unix(@t0) + 300})
    refute Auth.fresh?(%{session | "cupel_issued_at" => DateTime.to_unix(@t0) + 301})
    refute Auth.fresh?(%{session | "cupel_issued_at" => DateTime.to_unix(@t0) + 7_200})

    # A session signed before the issue time existed is expired, not trusted forever.
    refute session |> Map.delete("cupel_issued_at") |> Auth.fresh?()
    refute session |> Map.delete("cupel_session_max_age") |> Auth.fresh?()
    refute session |> Map.delete("cupel_now") |> Auth.fresh?()
  end

  # G27: the mount of an expired session runs with no scopes, so it loads nothing before
  # the reload; the reconnect test above shows the reload itself.
  test "an expired session mounts with no scopes" do
    session = %{
      "cupel_access" => %{"allowed" => true, "reason" => nil, "scopes" => :all},
      "cupel_path" => "/cupel",
      "cupel_config" => {Cupel.Test.DashboardConfig, :build, []},
      "cupel_live_socket_path" => "/live",
      "cupel_issued_at" => DateTime.to_unix(@t0) - 3601,
      "cupel_session_max_age" => 3600,
      "cupel_now" => {__MODULE__, :at_t0, []}
    }

    assert {:cont, socket} = Auth.on_mount(:default, %{}, session, live_socket())
    assert socket.assigns.cupel_scopes == []
    assert socket.assigns.cupel_session_expired

    fresh = %{session | "cupel_issued_at" => DateTime.to_unix(@t0)}
    assert {:cont, socket} = Auth.on_mount(:default, %{}, fresh, live_socket())
    assert socket.assigns.cupel_scopes == :all
    refute socket.assigns.cupel_session_expired
  end

  defp live_socket do
    %Phoenix.LiveView.Socket{
      router: Cupel.Test.Router,
      view: Cupel.Web.TraceListLive,
      endpoint: Cupel.Test.Endpoint,
      private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }
  end

  # G27: the option is validated when the router compiles.
  test ":session_max_age and :now are validated at compile time" do
    assert {_, _, _, %{session_max_age: 3600, now: {Auth, :now, []}}} =
             Router.__options__([], :prod)

    assert {_, _, _, %{session_max_age: 60}} = Router.__options__([session_max_age: 60], :prod)

    for bad <- [0, -1, 1.5, "3600"] do
      assert_raise ArgumentError, ~r/option :session_max_age must be a positive integer/, fn ->
        Router.__options__([session_max_age: bad], :prod)
      end
    end

    assert_raise ArgumentError, ~r/option :now must be a \{module, function, args\}/, fn ->
      Router.__options__([now: &DateTime.utc_now/0], :prod)
    end
  end

  # G27: the default clock is the real one.
  test "the default clock reads the time" do
    before = DateTime.utc_now()
    assert DateTime.compare(Auth.now(%{}), before) in [:gt, :eq]
  end

  @spec at_t0(map()) :: DateTime.t()
  def at_t0(_session), do: @t0

  defp access do
    {_, _, _, access} =
      Router.__options__(
        [
          resolver: Cupel.Test.Resolver,
          config: {Cupel.Test.DashboardConfig, :build, []},
          now: {Cupel.Test.Clock, :now, []}
        ],
        :test,
        "/cupel"
      )

    access
  end
end
