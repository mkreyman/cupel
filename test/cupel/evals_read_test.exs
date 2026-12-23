defmodule Cupel.EvalsReadTest do
  # The read functions the experiments screens use (US-1.17): list, count and get
  # experiments, list and count results, compare two experiments, and the status fields
  # summary/2 adds. Rows are inserted directly, so each test sets the exact state it reads.
  use Cupel.DataCase, async: true

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Experiment
  alias Cupel.Result

  setup do
    %{cfg: config([])}
  end

  defp dataset!(cfg, attrs \\ []) do
    {:ok, ds} = Datasets.create_dataset(dataset(attrs), config: cfg)
    ds
  end

  defp examples!(ds, cfg, n) do
    for i <- 1..n do
      {:ok, ex} = Datasets.add_example(ds, example(input: %{"q" => "q#{i}"}), config: cfg)
      ex
    end
  end

  defp experiment!(ds, attrs \\ []) do
    row = experiment(Keyword.merge([dataset_id: ds.id, scope: ds.scope], attrs))
    {1, [%{id: id}]} = Repo.insert_all(Experiment, [row], returning: [:id])
    id
  end

  defp result!(experiment_id, example, attrs \\ []) do
    row = result(Keyword.merge([experiment_id: experiment_id, example_id: example.id], attrs))
    {1, _} = Repo.insert_all(Result, [row])
    :ok
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp score(s), do: %{"exact_match" => %{"score" => s, "details" => %{}}}

  defp collect_sql do
    receive do
      {:sql, sql} -> [sql | collect_sql()]
    after
      0 -> []
    end
  end

  describe "list_experiments/1 and count_experiments/1" do
    test "newest first, paged, with dataset name, result count and scope", %{cfg: cfg} do
      d1 = dataset!(cfg, scope: "read-t1", name: "d1")
      d2 = dataset!(cfg, scope: "read-t2", name: "d2")
      [ex | _] = examples!(d1, cfg, 2)

      old = experiment!(d1, name: "old", started_at: ago(60))
      new = experiment!(d1, name: "new", started_at: ago(10))
      other = experiment!(d2, name: "other")
      result!(new, ex)

      assert {:ok, [first, second]} = Evals.list_experiments(config: cfg, scopes: ["read-t1"])
      assert {first.id, second.id} == {new, old}
      assert first.dataset_name == "d1"
      assert first.result_count == 1
      assert second.result_count == 0
      assert {:ok, 2} = Evals.count_experiments(config: cfg, scopes: ["read-t1"])

      assert {:ok, [%{id: ^old}]} =
               Evals.list_experiments(config: cfg, scopes: ["read-t1"], limit: 1, offset: 1)

      assert {:ok, all} = Evals.list_experiments(config: cfg)
      assert other in Enum.map(all, & &1.id)

      assert {:ok, []} = Evals.list_experiments(config: cfg, scopes: [])
      assert {:ok, 0} = Evals.count_experiments(config: cfg, scopes: [])
      assert {:ok, []} = Evals.list_experiments(config: cfg, scopes: ["nobody"])
    end

    test "the :dataset_id filter narrows and never widens the scopes", %{cfg: cfg} do
      d1 = dataset!(cfg, scope: "read-t1")
      d2 = dataset!(cfg, scope: "read-t1")
      d3 = dataset!(cfg, scope: "read-t2")
      experiment!(d1)
      b = experiment!(d2)
      experiment!(d3)

      assert {:ok, [%{id: ^b}]} =
               Evals.list_experiments(config: cfg, scopes: ["read-t1"], dataset_id: d2.id)

      assert {:ok, 1} =
               Evals.count_experiments(config: cfg, scopes: ["read-t1"], dataset_id: d2.id)

      assert {:ok, []} =
               Evals.list_experiments(config: cfg, scopes: ["read-t1"], dataset_id: d3.id)

      assert {:ok, 0} =
               Evals.count_experiments(config: cfg, scopes: ["read-t1"], dataset_id: d3.id)

      assert {:ok, []} = Evals.list_experiments(config: cfg, dataset_id: "x")
      assert {:ok, 0} = Evals.count_experiments(config: cfg, dataset_id: -1)
    end

    test "stalled: no result stored within :stopped_after", %{cfg: cfg} do
      ds = dataset!(cfg)
      [ex1, ex2] = examples!(ds, cfg, 2)
      fresh = experiment!(ds, started_at: ago(600))
      result!(fresh, ex1, inserted_at: ago(5))
      stale = experiment!(ds, started_at: ago(600))
      result!(stale, ex2, inserted_at: ago(360))
      empty_new = experiment!(ds, started_at: ago(5))
      empty_old = experiment!(ds, started_at: ago(400))

      {:ok, rows} = Evals.list_experiments(config: cfg)
      stalled = Map.new(rows, &{&1.id, &1.stalled})

      assert stalled == %{fresh => false, stale => true, empty_new => false, empty_old => true}

      {:ok, rows} = Evals.list_experiments(config: cfg, stopped_after: 1_000)
      assert Map.new(rows, &{&1.id, &1.stalled})[fresh] == true
    end

    test "a database failure is tagged" do
      assert {:error, :unavailable} =
               Evals.list_experiments(config: config(repo: Cupel.Test.FailingRepo))

      assert {:error, :timeout} =
               Evals.count_experiments(config: config(repo: Cupel.Test.TimeoutRepo))
    end
  end

  describe "get_experiment/2" do
    test "returns one visible experiment with its dataset name", %{cfg: cfg} do
      ds = dataset!(cfg, scope: "read-t1", name: "tickets")
      id = experiment!(ds, name: "v1")

      assert {:ok, %Experiment{id: ^id, name: "v1", dataset_name: "tickets", result_count: 0}} =
               Evals.get_experiment(id, config: cfg, scopes: ["read-t1"])

      assert {:error, :not_found} = Evals.get_experiment(id, config: cfg, scopes: ["read-t2"])
      assert {:error, :not_found} = Evals.get_experiment(id, config: cfg, scopes: [])
      assert {:error, :not_found} = Evals.get_experiment(999_999_999, config: cfg)
      assert {:error, :not_found} = Evals.get_experiment("1", config: cfg)

      assert {:error, :unavailable} =
               Evals.get_experiment(1, config: config(repo: Cupel.Test.FailingRepo))
    end
  end

  describe "list_results/2 and count_results/2" do
    test "by example id with the example, paged, scoped", %{cfg: cfg} do
      ds = dataset!(cfg, scope: "read-t1")
      [e1, e2, e3] = examples!(ds, cfg, 3)
      x = experiment!(ds)
      result!(x, e3)
      result!(x, e1, status: :error, output: nil, error: ":rate_limited")
      result!(x, e2)

      assert {:ok, [r1, r2, r3]} = Evals.list_results(x, config: cfg, scopes: ["read-t1"])
      assert Enum.map([r1, r2, r3], & &1.example_id) == [e1.id, e2.id, e3.id]
      assert r1.status == :error
      assert r1.example.input == e1.input
      assert {:ok, 3} = Evals.count_results(x, config: cfg, scopes: ["read-t1"])

      assert {:ok, [%Result{example_id: id}]} =
               Evals.list_results(x, config: cfg, limit: 1, offset: 1)

      assert id == e2.id

      assert {:ok, []} = Evals.list_results(x, config: cfg, scopes: ["read-t2"])
      assert {:ok, 0} = Evals.count_results(x, config: cfg, scopes: ["read-t2"])
      assert {:ok, []} = Evals.list_results("x", config: cfg)

      assert {:error, :timeout} =
               Evals.list_results(x, config: config(repo: Cupel.Test.TimeoutRepo))
    end
  end

  describe "compare/3" do
    setup %{cfg: cfg} do
      ds = dataset!(cfg, scope: "read-t1")
      exs = examples!(ds, cfg, 3)
      a = experiment!(ds, name: "a")
      b = experiment!(ds, name: "b")
      %{ds: ds, exs: exs, a: a, b: b}
    end

    test "one row per example of the shared dataset, a missing result as nil", ctx do
      %{cfg: cfg, exs: [e1, e2, e3], a: a, b: b} = ctx
      result!(a, e1, scores: score(1.0))
      result!(a, e2, scores: score(0.0))
      result!(b, e2, scores: score(1.0))
      result!(b, e3, status: :error, output: nil, scores: %{})

      assert {:ok, [r1, r2, r3]} = Evals.compare(a, b, config: cfg, scopes: ["read-t1"])
      assert Enum.map([r1, r2, r3], & &1.example.id) == [e1.id, e2.id, e3.id]
      assert r1.a.scores == score(1.0)
      assert r1.b == nil
      assert {r2.a.scores, r2.b.scores} == {score(0.0), score(1.0)}
      assert r3.a == nil
      assert r3.b.status == :error

      assert {:ok, [%{example: %{id: id}}]} =
               Evals.compare(a, b, config: cfg, limit: 1, offset: 2)

      assert id == e3.id
    end

    # G25, AC-1.20.7: content: false loads no input, expected or output, and the SQL never
    # selects those columns.
    test "content: false reads no content columns", ctx do
      %{cfg: cfg, exs: [e1 | _], a: a, b: b} = ctx
      result!(a, e1, output: %{"value" => "secret answer"}, scores: score(1.0))
      result!(b, e1, status: :error, output: nil, error: "boom")

      test_pid = self()
      handler = "g25-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:cupel, :test, :repo, :query],
        fn _event, _measurements, meta, _ ->
          # The handler runs in the querying process: keep only this test's queries.
          if self() == test_pid, do: send(test_pid, {:sql, meta.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, [row | _]} = Evals.compare(a, b, config: cfg, content: false)
      :telemetry.detach(handler)

      # Unselected fields keep the schema's defaults, never the stored values.
      assert row.example.id == e1.id
      assert e1.input == %{"q" => "q1"}
      assert row.example.input == %Cupel.Example{}.input
      assert row.example.expected == %Cupel.Example{}.expected
      assert row.a.output == nil
      assert row.a.scores == score(1.0)
      assert row.b.error == "boom"

      sqls = collect_sql()
      compare_sql = Enum.find(sqls, &(&1 =~ "LEFT OUTER JOIN"))
      assert compare_sql, "no compare query seen in #{inspect(sqls)}"
      refute compare_sql =~ ~r/\.\"?input\"?/
      refute compare_sql =~ ~r/\.\"?expected\"?/
      refute compare_sql =~ ~r/\.\"?output\"?/
      refute compare_sql =~ ~r/\.\"?metadata\"?/

      # The same page with content selects them, so the refutations above can fail.
      :telemetry.attach(
        handler,
        [:cupel, :test, :repo, :query],
        fn _event, _measurements, meta, _ ->
          if self() == test_pid, do: send(test_pid, {:sql, meta.query})
        end,
        nil
      )

      assert {:ok, [full | _]} = Evals.compare(a, b, config: cfg)
      :telemetry.detach(handler)
      assert full.a.output == %{"value" => "secret answer"}
      full_sql = Enum.find(collect_sql(), &(&1 =~ "LEFT OUTER JOIN"))
      assert full_sql =~ ~r/\.\"?output\"?/
      assert full_sql =~ ~r/\.\"?input\"?/
    end

    test "different datasets, unknown or hidden ids, and failures", ctx do
      %{cfg: cfg, a: a} = ctx
      other = experiment!(dataset!(cfg, scope: "read-t1"))
      hidden = experiment!(dataset!(cfg, scope: "read-t2"))

      assert {:error, :different_datasets} = Evals.compare(a, other, config: cfg)
      assert {:error, :not_found} = Evals.compare(a, 999_999_999, config: cfg)
      assert {:error, :not_found} = Evals.compare(a, hidden, config: cfg, scopes: ["read-t1"])
      assert {:error, :not_found} = Evals.compare(a, a, config: cfg, scopes: [])
      assert {:error, :not_found} = Evals.compare("a", a, config: cfg)
      assert {:ok, _} = Evals.compare(a, a, config: cfg)

      assert {:error, :unavailable} =
               Evals.compare(a, a, config: config(repo: Cupel.Test.FailingRepo))

      assert {:error, :timeout} =
               Evals.compare(a, a, config: config(repo: Cupel.Test.TimeoutRepo))
    end
  end

  describe "summary/2 status fields" do
    test "finished_at and stalled, read with the database's clock", %{cfg: cfg} do
      ds = dataset!(cfg)
      [e1, e2] = examples!(ds, cfg, 2)
      running = experiment!(ds, started_at: ago(900))
      result!(running, e1, inserted_at: ago(5))
      stopped = experiment!(ds, started_at: ago(900))
      result!(stopped, e2, inserted_at: ago(360))
      finished_at = DateTime.utc_now()
      finished = experiment!(ds, finished_at: finished_at)

      assert {:ok, %{stalled: false, finished_at: nil}} = Evals.summary(running, config: cfg)
      assert {:ok, %{stalled: true, finished_at: nil}} = Evals.summary(stopped, config: cfg)

      assert {:ok, %{stalled: false}} =
               Evals.summary(stopped, config: cfg, stopped_after: 600_000)

      assert {:ok, %{finished_at: %DateTime{} = at}} = Evals.summary(finished, config: cfg)

      assert DateTime.compare(
               DateTime.truncate(at, :second),
               DateTime.truncate(finished_at, :second)
             ) == :eq
    end

    # G18: the stalled flag compares timestamptz columns with now(), so the session's
    # TimeZone cannot move it. Under America/Los_Angeles a naive UTC "now" read as local
    # time is 8 hours ahead (a fresh result read stalled); under Asia/Tokyo it is 9 hours
    # behind (a 10-minute-old result read running).
    for zone <- ["America/Los_Angeles", "Asia/Tokyo"] do
      test "stalled does not depend on the session time zone (#{zone})", %{cfg: cfg} do
        ds = dataset!(cfg)
        [e1, e2] = examples!(ds, cfg, 2)
        running = experiment!(ds, started_at: ago(900))
        result!(running, e1, inserted_at: ago(1))
        stopped = experiment!(ds, started_at: ago(900))
        result!(stopped, e2, inserted_at: ago(600))
        empty_new = experiment!(ds, started_at: ago(1))
        empty_old = experiment!(ds, started_at: ago(600))

        # The sandbox's transaction ends with the test, and SET LOCAL with it.
        Repo.query!("SET LOCAL TimeZone = '#{unquote(zone)}'")
        assert %{rows: [[unquote(zone)]]} = Repo.query!("SHOW TimeZone")

        assert {:ok, %{stalled: false}} = Evals.summary(running, config: cfg)
        assert {:ok, %{stalled: true}} = Evals.summary(stopped, config: cfg)
        assert {:ok, %{stalled: false}} = Evals.summary(empty_new, config: cfg)
        assert {:ok, %{stalled: true}} = Evals.summary(empty_old, config: cfg)

        {:ok, rows} = Evals.list_experiments(config: cfg)

        assert Map.new(rows, &{&1.id, &1.stalled}) == %{
                 running => false,
                 stopped => true,
                 empty_new => false,
                 empty_old => true
               }

        assert {:ok, %{stalled: false}} = Evals.get_experiment(running, config: cfg)
        assert {:ok, %{stalled: true}} = Evals.get_experiment(stopped, config: cfg)
      end
    end
  end
end
