defmodule Cupel.StoreTest do
  use Cupel.DataCase, async: true

  alias Cupel.Span
  alias Cupel.Store
  alias Cupel.Test.RepoErrors
  alias Ecto.Adapters.SQL

  setup do
    %{cfg: config([])}
  end

  defp insert!(spans, cfg) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: cfg)
    spans
  end

  defp root_ids({:ok, spans}), do: Enum.map(spans, & &1.trace_id)

  # TC-1.3.1
  describe "insert_all/2" do
    test "writes valid spans, skips invalid ones, and stores a re-sent batch once", %{cfg: cfg} do
      spans = trace(spans: 3) ++ [span(%{kind: :foo})]

      assert Store.insert_all(spans, config: cfg) == {:ok, %{inserted: 3, invalid: 1}}

      assert Store.insert_all(Enum.take(spans, 3), config: cfg) ==
               {:ok, %{inserted: 0, invalid: 0}}

      assert Repo.aggregate(Span, :count) == 3
    end

    test "stores a span sent twice in one batch once", %{cfg: cfg} do
      span = span(%{})
      assert Store.insert_all([span, span], config: cfg) == {:ok, %{inserted: 1, invalid: 0}}
    end

    test "an empty or all-invalid batch makes no database call" do
      cfg = config(repo: Cupel.Test.FailingRepo)
      assert Store.insert_all([], config: cfg) == {:ok, %{inserted: 0, invalid: 0}}

      assert Store.insert_all([span(%{name: ""})], config: cfg) ==
               {:ok, %{inserted: 0, invalid: 1}}
    end

    test "writes a batch larger than one chunk", %{cfg: cfg} do
      spans = for _ <- 1..2_101, do: span(%{})
      assert Store.insert_all(spans, config: cfg) == {:ok, %{inserted: 2_101, invalid: 0}}
      assert Repo.aggregate(Span, :count) == 2_101
    end

    test "writes into the configured prefix" do
      prefix = "sl_store_#{System.unique_integer([:positive])}"
      Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

      Repo.query!(
        ~s[CREATE TABLE "#{prefix}".cupel_spans (LIKE public.cupel_spans INCLUDING ALL)]
      )

      cfg = config(prefix: prefix)

      assert {:ok, %{inserted: 3}} = Store.insert_all(trace(spans: 3), config: cfg)
      assert Repo.aggregate(Span, :count) == 0
      assert {:ok, 1} = Store.count_traces(config: cfg)
    end
  end

  # TC-1.3.2
  describe "database errors" do
    test "come back as tagged tuples, never raised" do
      cfg = config(repo: Cupel.Test.FailingRepo)

      assert Store.insert_all([span(%{})], config: cfg, raise: RepoErrors.timeout()) ==
               {:error, :timeout}

      assert Store.list_traces(config: cfg, raise: %Postgrex.Error{}) == {:error, :unavailable}

      assert Store.list_traces(
               config: cfg,
               raise: %Postgrex.Error{postgres: %{code: :undefined_table}}
             ) == {:error, :unavailable}

      assert Store.get_trace("abc",
               config: cfg,
               raise: %DBConnection.ConnectionError{message: "connection refused"}
             ) == {:error, :unavailable}

      assert Store.count_traces(config: cfg) == {:error, :unavailable}
    end

    test "a query past its timeout is :timeout in every shape" do
      cfg = config(repo: Cupel.Test.FailingRepo)

      for error <- [
            RepoErrors.timeout(),
            RepoErrors.checkout_timeout(),
            RepoErrors.queue_timeout()
          ] do
        assert Store.insert_all([span(%{})], config: cfg, raise: error) == {:error, :timeout}
        assert Store.list_traces(config: cfg, raise: error) == {:error, :timeout}
        assert Store.count_traces(config: cfg, raise: error) == {:error, :timeout}
        assert Store.get_trace("abc", config: cfg, raise: error) == {:error, :timeout}
      end

      cfg = config(repo: Cupel.Test.TimeoutRepo)
      assert Store.list_traces(config: cfg) == {:error, :timeout}
    end

    test "PagedFailingRepo serves page 1 and fails every later page", %{cfg: cfg} do
      insert!(trace(spans: 2), cfg)
      paged = config(repo: Cupel.Test.PagedFailingRepo)

      assert {:ok, [_]} = Store.list_traces(config: paged)
      assert {:ok, [_]} = Store.list_traces(config: paged, offset: 0)
      assert Store.count_traces(config: paged) == {:ok, 1}
      assert Store.list_traces(config: paged, offset: 50) == {:error, :unavailable}
    end

    test "a repo that is not started is :unavailable" do
      cfg = config(repo: Cupel.Test.UnstartedRepo)
      assert Store.list_traces(config: cfg) == {:error, :unavailable}
      assert Store.count_traces(config: cfg) == {:error, :unavailable}
      assert Store.get_trace("abc", config: cfg) == {:error, :unavailable}
      assert Store.insert_all([span(%{})], config: cfg) == {:error, :unavailable}
    end

    # Design principle 6: no started instance degrades, it never raises. No test starts an
    # instance under the default name Cupel, so the default lookup misses here.
    test "with no :config and no instance started as Cupel, every call is :not_started" do
      assert Cupel.Config.fetch(Cupel) == :error
      assert Store.list_traces() == {:error, :not_started}
      assert Store.count_traces() == {:error, :not_started}
      assert Store.get_trace("abc") == {:error, :not_started}
      assert Store.insert_all([span(%{})]) == {:error, :not_started}
    end

    test "an exception that is not a database error is not swallowed" do
      cfg = config(repo: Cupel.Test.FailingRepo)

      assert_raise ArgumentError, fn ->
        Store.list_traces(config: cfg, raise: %ArgumentError{message: "bug"})
      end
    end
  end

  # TC-1.3.3
  describe "list_traces/1" do
    setup %{cfg: cfg} do
      base = ~U[2026-11-12 00:00:00.000000Z]

      traces =
        for i <- 1..55 do
          insert!(trace(spans: 3, started_at: DateTime.add(base, i * 60, :second)), cfg)
        end

      %{traces: traces}
    end

    test "returns roots only, newest first, 50 per page", %{cfg: cfg, traces: traces} do
      newest_first = traces |> Enum.reverse() |> Enum.map(&hd(&1).trace_id)

      assert {:ok, page1} = Store.list_traces(config: cfg)
      assert length(page1) == 50
      assert Enum.all?(page1, &match?(%Span{parent_span_id: nil}, &1))
      assert Enum.map(page1, & &1.trace_id) == Enum.take(newest_first, 50)

      assert root_ids(Store.list_traces(config: cfg, offset: 50)) == Enum.drop(newest_first, 50)
      assert {:ok, capped} = Store.list_traces(config: cfg, limit: 1_000)
      assert length(capped) == 55
    end

    test "caps a page at 200 rows", %{cfg: cfg} do
      insert!(for(_ <- 1..200, do: span(%{})), cfg)
      assert {:ok, page} = Store.list_traces(config: cfg, limit: 1_000)
      assert length(page) == 200
    end

    test "breaks a started_at tie by id descending", %{cfg: cfg} do
      at = ~U[2030-01-01 00:00:00.000000Z]
      [a] = insert!([span(%{started_at: at})], cfg)
      [b] = insert!([span(%{started_at: at})], cfg)
      assert {:ok, [first, second | _]} = Store.list_traces(config: cfg)
      assert {first.span_id, second.span_id} == {b.span_id, a.span_id}
    end

    test "ignores a bad limit or offset", %{cfg: cfg} do
      assert {:ok, page} = Store.list_traces(config: cfg, limit: 0, offset: -3)
      assert length(page) == 50
      assert {:ok, page} = Store.list_traces(config: cfg, limit: "10")
      assert length(page) == 50
    end
  end

  # TC-1.3.4
  describe "filters" do
    setup %{cfg: cfg} do
      a_root = span(%{scope: "tenant-a", started_at: ~U[2026-11-12 10:00:00Z]})

      a = [
        a_root,
        span(%{
          trace_id: a_root.trace_id,
          parent_span_id: a_root.span_id,
          scope: "tenant-a",
          model: "claude-sonnet-4-5",
          started_at: ~U[2026-11-12 10:00:01Z]
        })
      ]

      b_root = span(%{scope: "tenant-b", started_at: ~U[2026-11-12 12:00:00Z]})

      b = [
        b_root,
        span(%{
          trace_id: b_root.trace_id,
          parent_span_id: b_root.span_id,
          kind: :tool,
          scope: "tenant-b",
          status: :error,
          model: "gpt-5",
          started_at: ~U[2026-11-12 12:00:01Z]
        })
      ]

      insert!(a ++ b, cfg)
      %{a: a_root.trace_id, b: b_root.trace_id}
    end

    test "each filter narrows the list", %{cfg: cfg, a: a, b: b} do
      assert root_ids(Store.list_traces(config: cfg, scope: "tenant-a")) == [a]
      assert root_ids(Store.list_traces(config: cfg, model: "gpt-5")) == [b]
      assert root_ids(Store.list_traces(config: cfg, status: :error)) == [b]
      assert root_ids(Store.list_traces(config: cfg, status: :ok)) == [a]

      assert root_ids(
               Store.list_traces(
                 config: cfg,
                 from: ~U[2026-11-12 11:00:00Z],
                 to: ~U[2026-11-12 13:00:00Z]
               )
             ) == [b]
    end

    test "from is inclusive and to is exclusive", %{cfg: cfg, a: a, b: b} do
      assert root_ids(Store.list_traces(config: cfg, from: ~U[2026-11-12 10:00:00Z])) == [b, a]
      assert root_ids(Store.list_traces(config: cfg, to: ~U[2026-11-12 12:00:00Z])) == [a]
    end

    test "filters combine", %{cfg: cfg} do
      assert {:ok, []} = Store.list_traces(config: cfg, scope: "tenant-a", status: :error)
      assert {:ok, 0} = Store.count_traces(config: cfg, scope: "tenant-a", model: "gpt-5")
    end

    test "a nil filter value is no filter", %{cfg: cfg, a: a, b: b} do
      assert root_ids(Store.list_traces(config: cfg, scope: nil, model: nil, status: nil)) == [
               b,
               a
             ]
    end
  end

  # TC-1.3.5
  describe "count_traces/1" do
    test "matches the filtered total and ignores limit and offset", %{cfg: cfg} do
      base = ~U[2026-11-12 00:00:00Z]

      for i <- 1..55 do
        status = if i <= 5, do: :error, else: :ok
        [root | children] = trace(spans: 3, started_at: DateTime.add(base, i * 60, :second))
        children = Enum.map(children, &%{&1 | status: status})
        insert!([root | children], cfg)
      end

      assert Store.count_traces(config: cfg) == {:ok, 55}
      assert Store.count_traces(config: cfg, status: :error, limit: 1, offset: 3) == {:ok, 5}
      assert Store.count_traces(config: cfg, status: :ok) == {:ok, 50}
    end
  end

  # TC-1.3.6
  describe "scopes" do
    setup %{cfg: cfg} do
      [ta | _] = insert!(trace(spans: 2, scope: "tenant-a"), cfg)
      [tb | _] = insert!(trace(spans: 2, scope: "tenant-b"), cfg)
      [tn | _] = insert!(trace(spans: 2, scope: nil), cfg)
      %{a: ta.trace_id, b: tb.trace_id, n: tn.trace_id}
    end

    test "a viewer restricted to one scope never sees another", %{cfg: cfg, a: a, b: b, n: n} do
      only_a = [config: cfg, scopes: ["tenant-a"]]

      assert root_ids(Store.list_traces(only_a)) == [a]
      assert Store.count_traces(only_a) == {:ok, 1}
      assert Store.get_trace(b, only_a) == {:error, :not_found}
      assert Store.get_trace(n, only_a) == {:error, :not_found}
      assert {:ok, %{spans: [_, _]}} = Store.get_trace(a, only_a)

      assert Store.list_traces(config: cfg, scopes: []) == {:ok, []}
      assert Store.count_traces(config: cfg, scopes: []) == {:ok, 0}
      assert Store.get_trace(a, config: cfg, scopes: []) == {:error, :not_found}

      assert {:ok, all} = Store.list_traces(config: cfg, scopes: :all)
      assert all |> Enum.map(& &1.trace_id) |> Enum.sort() == Enum.sort([a, b, n])
      assert Store.count_traces(config: cfg) == {:ok, 3}

      assert Store.list_traces(config: cfg, scope: "tenant-b", scopes: ["tenant-a"]) == {:ok, []}
    end

    test "an untagged child is visible wherever its root is", %{cfg: cfg} do
      root = span(%{scope: "tenant-a", started_at: ~U[2026-11-12 10:00:00Z]})

      children =
        for i <- 1..2 do
          span(%{
            trace_id: root.trace_id,
            parent_span_id: root.span_id,
            scope: nil,
            started_at: DateTime.add(root.started_at, i, :second)
          })
        end

      insert!([root | children], cfg)

      assert {:ok, %{spans: spans}} =
               Store.get_trace(root.trace_id, config: cfg, scopes: ["tenant-a"])

      assert length(spans) == 3
    end

    test "a child in another scope is hidden and decides no filter", %{cfg: cfg} do
      root = span(%{scope: "tenant-a", started_at: ~U[2026-11-12 10:00:00Z]})

      child =
        span(%{
          trace_id: root.trace_id,
          parent_span_id: root.span_id,
          scope: "tenant-b",
          status: :error,
          model: "gpt-5",
          started_at: ~U[2026-11-12 10:00:01Z]
        })

      insert!([root, child], cfg)
      only_a = [config: cfg, scopes: ["tenant-a"]]

      refute root.trace_id in root_ids(Store.list_traces([{:model, "gpt-5"} | only_a]))
      refute root.trace_id in root_ids(Store.list_traces([{:status, :error} | only_a]))
      assert root.trace_id in root_ids(Store.list_traces([{:status, :ok} | only_a]))

      assert {:ok, %{spans: [visible]}} = Store.get_trace(root.trace_id, only_a)
      assert visible.span_id == root.span_id

      # Under :all the same child decides both filters.
      assert root.trace_id in root_ids(Store.list_traces(config: cfg, model: "gpt-5"))
      assert root.trace_id in root_ids(Store.list_traces(config: cfg, status: :error))
    end

    test "a nil-scope span whose root is missing is shown only under :all", %{cfg: cfg} do
      orphan = span(%{parent_span_id: "00000000000000aa", scope: nil})
      insert!([orphan], cfg)

      assert Store.get_trace(orphan.trace_id, config: cfg, scopes: ["tenant-a"]) ==
               {:error, :not_found}

      assert {:ok, %{spans: [_]}} = Store.get_trace(orphan.trace_id, config: cfg)
    end

    test "a scopes value that is not a list of strings shows nothing", %{cfg: cfg, a: a} do
      assert Store.list_traces(config: cfg, scopes: "tenant-a") == {:ok, []}
      assert Store.count_traces(config: cfg, scopes: nil) == {:ok, 0}
      assert Store.get_trace(a, config: cfg, scopes: [:tenant_a]) == {:error, :not_found}
    end
  end

  # TC-1.3.7
  describe "get_trace/2" do
    test "returns the trace's spans in start order", %{cfg: cfg} do
      root = span(%{started_at: ~U[2026-11-12 10:00:00Z]})

      children =
        for s <- [3, 1, 2] do
          span(%{
            trace_id: root.trace_id,
            parent_span_id: root.span_id,
            started_at: DateTime.add(root.started_at, s, :second),
            name: "s#{s}"
          })
        end

      insert!(Enum.reverse([root | children]), cfg)

      assert {:ok, %{spans: spans, truncated: false}} =
               Store.get_trace(root.trace_id, config: cfg)

      assert Enum.map(spans, & &1.name) == ["span", "s1", "s2", "s3"]

      assert Store.get_trace("0000000000000000000000000000ffff", config: cfg) ==
               {:error, :not_found}
    end

    # Design principle 6: one runaway trace never loads unbounded rows.
    test "caps the spans at :max_spans, default 2,000, and says it truncated", %{cfg: cfg} do
      root = span(%{started_at: ~U[2026-11-12 10:00:00Z]})

      children =
        for i <- 1..2_001 do
          span(%{
            trace_id: root.trace_id,
            parent_span_id: root.span_id,
            started_at: DateTime.add(root.started_at, i, :millisecond),
            name: "c#{i}"
          })
        end

      insert!([root | children], cfg)

      assert {:ok, %{spans: spans, truncated: true}} = Store.get_trace(root.trace_id, config: cfg)
      assert length(spans) == 2_000
      assert hd(spans).span_id == root.span_id
      assert List.last(spans).name == "c1999"

      assert {:ok, %{spans: [first, second], truncated: true}} =
               Store.get_trace(root.trace_id, config: cfg, max_spans: 2)

      assert {first.span_id, second.name} == {root.span_id, "c1"}

      # A trace of exactly :max_spans spans is complete, not truncated.
      assert {:ok, %{spans: all, truncated: false}} =
               Store.get_trace(root.trace_id, config: cfg, max_spans: 2_002)

      assert length(all) == 2_002

      # A bad :max_spans falls back to the default.
      assert {:ok, %{spans: default, truncated: true}} =
               Store.get_trace(root.trace_id, config: cfg, max_spans: 0)

      assert length(default) == 2_000
    end

    test "a trace_id that is not a string is not found", %{cfg: cfg} do
      assert Store.get_trace(nil, config: cfg) == {:error, :not_found}
      assert Store.get_trace(123, config: cfg) == {:error, :not_found}
    end
  end

  # Review #6 finding 5: a caller string that Span.to_row would refuse on write (a NUL byte,
  # invalid UTF-8) never reaches Postgres, so a healthy database is never :unavailable.
  describe "text the database would refuse" do
    setup %{cfg: cfg} do
      [root | _] =
        insert!(
          trace(spans: 2, scope: "a", model: "m", name: "n", status: :error),
          cfg
        )

      %{id: root.trace_id}
    end

    @bad ["x\0", <<0>>, <<0xFF>>, "m" <> <<0xC3>>]

    test "get_trace with such a trace_id is not found", %{cfg: cfg, id: id} do
      for bad <- @bad ++ [id <> <<0>>] do
        assert Store.get_trace(bad, config: cfg) == {:error, :not_found}, inspect(bad)
      end
    end

    test "a text filter with such a value matches nothing", %{cfg: cfg} do
      for key <- [:model, :name, :scope], bad <- @bad do
        assert Store.list_traces([{key, bad}, config: cfg]) == {:ok, []}, inspect({key, bad})
        assert Store.count_traces([{key, bad}, config: cfg]) == {:ok, 0}, inspect({key, bad})
      end
    end

    test "a scopes list drops such entries", %{cfg: cfg, id: id} do
      for bad <- @bad do
        assert root_ids(Store.list_traces(config: cfg, scopes: ["a", bad])) == [id]
        assert Store.count_traces(config: cfg, scopes: [bad, "a"]) == {:ok, 1}
        assert {:ok, %{spans: [_, _]}} = Store.get_trace(id, config: cfg, scopes: ["a", bad])
        assert {:ok, %{^id => _}} = Store.trace_totals([id], config: cfg, scopes: [bad, "a"])
        assert {:ok, [%{calls: 2}]} = Store.usage(config: cfg, scopes: ["a", bad])

        assert Store.list_traces(config: cfg, scopes: [bad]) == {:ok, []}
        assert Store.get_trace(id, config: cfg, scopes: [bad]) == {:error, :not_found}
        assert Store.usage(config: cfg, scopes: [bad]) == {:ok, []}
      end
    end

    test "trace_totals skips such ids", %{cfg: cfg, id: id} do
      for bad <- @bad do
        assert {:ok, totals} = Store.trace_totals([bad, id], config: cfg)
        assert Map.keys(totals) == [id]
        assert Store.trace_totals([bad], config: cfg) == {:ok, %{}}
      end
    end
  end

  # G10: design rule 4, no public function raises because of a database-layer error. These
  # three escaped Store.guard/1 and so every Store, Datasets and Evals read.
  describe "driver and query errors outside Postgrex.Error" do
    test "are :unavailable from Store, Datasets and Evals" do
      cfg = config(repo: Cupel.Test.FailingRepo)

      for error <- [
            %DBConnection.EncodeError{message: "Postgrex expected a binary, got 1"},
            %Ecto.Query.CastError{
              message: "value `\"x\"` cannot be dumped",
              type: :id,
              value: "x"
            },
            %DBConnection.OwnershipError{message: "cannot find ownership process"}
          ] do
        assert Store.list_traces(config: cfg, raise: error) == {:error, :unavailable},
               inspect(error.__struct__)

        assert Store.usage(config: cfg, raise: error) == {:error, :unavailable}
        assert Cupel.Datasets.list_datasets(config: cfg, raise: error) == {:error, :unavailable}
        assert Cupel.Evals.list_experiments(config: cfg, raise: error) == {:error, :unavailable}
      end
    end
  end

  # Hardening #11 item 6: Cupel's own queries are not logged with their parameters (span
  # content) and are tagged for the host's Ecto telemetry handlers.
  describe "repo options" do
    defmodule OptsRepo do
      @moduledoc false
      # Cupel.Test.Repo, sending each call's options to the calling test.
      alias Cupel.Test.Repo

      @spec all(Ecto.Queryable.t(), keyword()) :: [term()]
      def all(query, opts),
        do: tap(Repo.all(query, opts), fn _ -> send(self(), {:opts, opts}) end)

      @spec one(Ecto.Queryable.t(), keyword()) :: term()
      def one(query, opts),
        do: tap(Repo.one(query, opts), fn _ -> send(self(), {:opts, opts}) end)

      @spec insert_all(module(), [map()], keyword()) :: {non_neg_integer(), nil | [term()]}
      def insert_all(schema, rows, opts) do
        send(self(), {:opts, opts})
        Repo.insert_all(schema, rows, opts)
      end
    end

    test "every call passes log: false and telemetry_options: [cupel: true]" do
      cfg = config(repo: OptsRepo)
      [root | _] = spans = trace(spans: 2, kind: :llm)

      calls = [
        fn -> Store.insert_all(spans, config: cfg) end,
        fn -> Store.list_traces(config: cfg) end,
        fn -> Store.count_traces(config: cfg) end,
        fn -> Store.get_trace(root.trace_id, config: cfg) end,
        fn -> Store.trace_totals([root.trace_id], config: cfg) end,
        fn -> Store.usage(config: cfg) end
      ]

      for call <- calls do
        assert {:ok, _} = call.()
        assert_received {:opts, opts}
        assert opts[:log] == false
        assert opts[:telemetry_options] == [cupel: true]
      end
    end

    test "the host's Ecto telemetry sees the tag on Cupel's queries" do
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cupel, :test, :repo, :query],
        fn _event, _measurements, metadata, _ ->
          if self() == test, do: send(test, {:query_options, metadata.options})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert {:ok, _} = Store.insert_all([span(%{})], config: config([]))
      assert_received {:query_options, [cupel: true]}
    end
  end

  # G9: Store.usage joins each LLM span to its trace root only when the root's scope is
  # needed (group_by :scope, or a scopes list); grouping by model or name under :all reads
  # the spans alone.
  describe "usage/1's root join" do
    defmodule RecordingRepo do
      @moduledoc false
      # Cupel.Test.Repo, sending each all/2 query to the calling test.
      alias Cupel.Test.Repo

      @spec all(Ecto.Queryable.t(), keyword()) :: [term()]
      def all(query, opts \\ []) do
        send(self(), {:query, query})
        Repo.all(query, opts)
      end
    end

    defp usage_sql(opts) do
      cfg = config(repo: RecordingRepo)
      assert {:ok, rows} = Store.usage([config: cfg] ++ opts)
      assert_received {:query, query}
      {sql, _params} = SQL.to_sql(:all, Repo, query)
      {sql, rows}
    end

    test "only for group_by :scope or a scopes list", %{cfg: cfg} do
      insert!(trace(spans: 3, kind: :llm, scope: "a", model: "m", name: "n"), cfg)

      for group_by <- [:model, :name] do
        {sql, rows} = usage_sql(group_by: group_by)
        assert rows |> Enum.map(& &1.calls) |> Enum.sum() == 3
        refute sql =~ "LATERAL", "group_by #{group_by} under :all joined the root: #{sql}"
      end

      {sql, [%{group: "a", calls: 3}]} = usage_sql(group_by: :scope)
      assert sql =~ "LATERAL"

      {sql, [%{group: "m", calls: 3}]} = usage_sql(group_by: :model, scopes: ["a"])
      assert sql =~ "LATERAL"

      {_sql, []} = usage_sql(group_by: :model, scopes: ["b"])
    end
  end
end
