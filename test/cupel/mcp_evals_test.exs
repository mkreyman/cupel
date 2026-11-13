defmodule Cupel.MCPEvalsTest do
  # The MCP eval tools (US-1.20), called through the /mcp mount of the test router, so the
  # resolver's scopes, the argument checks and the result encoder all take part.
  use Cupel.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Cupel.{Datasets, Evals, Experiment, Result, Store}

  @span_gone "This span is no longer stored, so it cannot be added."
  @trace_changed "This span's trace changed since the page loaded. Reload the trace and try again."
  @no_dataset "No dataset with that id is visible to you."
  @other_scope "That dataset is in another scope than this span, so the span cannot be added to it."
  @no_experiment "No experiment with that id is visible to you."
  @different "These experiments ran on different datasets, so they cannot be compared."
  @omitted "omitted: mcp_include_content is false"
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @eval_tools ~w(list_datasets add_span_to_dataset list_experiments experiment_summary compare_experiments)

  defmodule PruneOnDatasetInsertRepo do
    @moduledoc false
    # Cupel.Test.Repo, except that inserting a dataset first deletes the span whose span_id
    # the calling process put under :prune_on_dataset_insert: a prune that lands between the
    # tool's read of the span's scope and its copy (G16).
    import Ecto.Query, only: [from: 2]

    alias Cupel.Test.Repo

    @spec insert(term(), keyword()) :: term()
    def insert(%Ecto.Changeset{data: %Cupel.Dataset{}} = changeset, opts) do
      if span_id = Process.get(:prune_on_dataset_insert) do
        Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^span_id))
      end

      Repo.insert(changeset, opts)
    end

    def insert(struct, opts), do: Repo.insert(struct, opts)

    @spec all(term(), keyword()) :: term()
    def all(query, opts \\ []), do: Repo.all(query, opts)
    @spec one(term(), keyword()) :: term()
    def one(query, opts \\ []), do: Repo.one(query, opts)
    @spec insert_all(term(), list(), keyword()) :: term()
    def insert_all(schema, rows, opts \\ []), do: Repo.insert_all(schema, rows, opts)
    @spec transaction(term(), keyword()) :: term()
    def transaction(fun, opts \\ []), do: Repo.transaction(fun, opts)
    @spec rollback(term()) :: no_return()
    def rollback(value), do: Repo.rollback(value)
  end

  defp rpc(conn, method, params) do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", Jason.encode!(message))
    |> json_response(200)
  end

  # tools/call: {isError, the decoded JSON (or the text when it is not JSON)}.
  defp call_tool(conn, name, args) do
    %{"result" => %{"content" => [%{"text" => text}], "isError" => error?}} =
      rpc(conn, "tools/call", %{"name" => name, "arguments" => args})

    case Jason.decode(text) do
      {:ok, decoded} -> {error?, decoded}
      {:error, _} -> {error?, text}
    end
  end

  defp viewer(conn, scopes, config \\ %{}),
    do: viewer_conn(conn, %{"can_view" => true, "scopes" => scopes}, config)

  defp dataset!(attrs) do
    {:ok, dataset} = Datasets.create_dataset(dataset(attrs), config: config())
    dataset
  end

  defp examples!(dataset, n) do
    for i <- 1..n do
      {:ok, example} =
        Datasets.add_example(
          dataset,
          example(input: %{"q" => "q#{i}"}, expected: %{"value" => "a#{i}"}),
          config: config()
        )

      example
    end
  end

  defp experiment!(dataset, attrs) do
    row = experiment(Keyword.merge([dataset_id: dataset.id, scope: dataset.scope], attrs))
    {1, [%{id: id}]} = Repo.insert_all(Experiment, [row], returning: [:id])
    id
  end

  defp result!(experiment_id, example, attrs) do
    row = result(Keyword.merge([experiment_id: experiment_id, example_id: example.id], attrs))
    {1, _} = Repo.insert_all(Result, [row])
  end

  defp score(s), do: %{"exact_match" => %{"score" => s, "details" => %{}}}

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp store!(spans) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: config())
    spans
  end

  defp count_examples(dataset_id) do
    {:ok, n} = Datasets.count_examples(dataset_id, config: config())
    n
  end

  # TC-1.20.1 (AC-1.20.1)
  test "tools/list adds the five eval tools and initialize the evals sentence", %{conn: conn} do
    conn = viewer(conn, :all)

    %{"result" => %{"tools" => tools}} = rpc(conn, "tools/list", %{})
    names = Enum.map(tools, & &1["name"])

    assert names ==
             ["search_traces", "get_trace", "usage_summary"] ++ @eval_tools ++ ["load_guide"]

    for tool <- tools, tool["name"] in @eval_tools do
      assert is_binary(tool["description"]) and tool["description"] != ""
      assert %{"type" => "object", "additionalProperties" => false} = tool["inputSchema"]
    end

    %{"result" => %{"instructions" => instructions}} =
      rpc(conn, "initialize", %{"protocolVersion" => "2025-06-18"})

    assert instructions =~
             "For evals, list_experiments then compare_experiments with only_changed to see " <>
               "what a change made better or worse."
  end

  # TC-1.20.1 (AC-1.20.2)
  test "list_datasets: the viewer's scopes, example counts, paging", %{conn: conn} do
    acme = dataset!(scope: "acme", name: "acme-1", description: "first")
    examples!(acme, 2)
    acme2 = dataset!(scope: "acme", name: "acme-2")
    globex = dataset!(scope: "globex", name: "globex-1")

    conn = viewer(conn, ["acme"])
    assert {false, %{"datasets" => rows, "total" => 2}} = call_tool(conn, "list_datasets", %{})

    assert rows == [
             %{
               "id" => acme2.id,
               "name" => "acme-2",
               "scope" => "acme",
               "description" => nil,
               "example_count" => 0
             },
             %{
               "id" => acme.id,
               "name" => "acme-1",
               "scope" => "acme",
               "description" => "first",
               "example_count" => 2
             }
           ]

    refute Enum.any?(rows, &(&1["id"] == globex.id))

    assert {false, %{"datasets" => [%{"id" => id}], "total" => 2}} =
             call_tool(conn, "list_datasets", %{"limit" => 1, "offset" => 1})

    assert id == acme.id

    assert {true, "Invalid argument limit: must be an integer from 1 to 50."} =
             call_tool(conn, "list_datasets", %{"limit" => 51})
  end

  # TC-1.20.1 (AC-1.20.5)
  test "list_experiments: the viewer's scopes, newest first, by dataset", %{conn: conn} do
    acme = dataset!(scope: "acme")
    acme_other = dataset!(scope: "acme")
    globex = dataset!(scope: "globex")
    [example | _] = examples!(acme, 2)

    older =
      experiment!(acme,
        name: "older",
        task_version: "v1",
        started_at: ago(600),
        finished_at: ago(500)
      )

    result!(older, example, scores: score(1.0))
    newer = experiment!(acme, name: "newer", task_version: "v2", started_at: ago(60))
    other = experiment!(acme_other, name: "other", started_at: ago(30))
    hidden = experiment!(globex, name: "hidden", started_at: ago(10))

    conn = viewer(conn, ["acme"])

    assert {false, %{"experiments" => rows, "total" => 3}} =
             call_tool(conn, "list_experiments", %{})

    assert Enum.map(rows, & &1["id"]) == [other, newer, older]
    refute Enum.any?(rows, &(&1["id"] == hidden))

    assert %{
             "name" => "older",
             "dataset_id" => dataset_id,
             "task_version" => "v1",
             "status" => "finished",
             "results" => 1,
             "started_at" => started_at
           } = Enum.find(rows, &(&1["id"] == older))

    assert dataset_id == acme.id
    assert {:ok, _, _} = DateTime.from_iso8601(started_at)
    assert %{"status" => "running", "results" => 0} = Enum.find(rows, &(&1["id"] == newer))

    assert {false, %{"experiments" => rows, "total" => 2}} =
             call_tool(conn, "list_experiments", %{"dataset_id" => acme.id})

    assert Enum.map(rows, & &1["id"]) == [newer, older]

    assert {false, %{"experiments" => [], "total" => 0}} =
             call_tool(conn, "list_experiments", %{"dataset_id" => globex.id})
  end

  # TC-1.20.2 (AC-1.20.3, AC-1.20.4)
  test "add_span_to_dataset: by id, again, by a new name, pruned span, other scope",
       %{conn: conn} do
    root = span(scope: "acme", kind: :agent, name: "agent")

    llm =
      span(
        trace_id: root.trace_id,
        parent_span_id: root.span_id,
        started_at: DateTime.add(root.started_at, 1, :millisecond),
        kind: :llm,
        name: "llm.chat",
        input: %{"q" => "hi"},
        output: "hello"
      )

    store!([root, llm])

    acme = dataset!(scope: "acme", name: "acme-ds")
    globex = dataset!(scope: "globex", name: "globex-ds")
    conn = viewer(conn, ["acme"])
    ids = %{"trace_id" => root.trace_id, "span_id" => llm.span_id}

    assert {false,
            %{"dataset_id" => dataset_id, "example_id" => example_id, "outcome" => "created"}} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_id", acme.id))

    assert dataset_id == acme.id

    assert {false, %{"example_id" => ^example_id, "outcome" => "existing"}} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_id", acme.id))

    assert count_examples(acme.id) == 1

    # The llm span's own scope is nil: the new dataset takes its root's scope.
    assert {false, %{"dataset_id" => new_id, "outcome" => "created"}} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_name", "new-ds"))

    assert {:ok, %{id: ^new_id, scope: "acme", example_count: 1}} =
             Datasets.get_dataset_by_name("acme", "new-ds", config: config())

    # A name that exists resolves to that dataset.
    assert {false, %{"dataset_id" => ^new_id, "outcome" => "existing"}} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_name", "new-ds"))

    assert {true, @no_dataset} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_id", globex.id))

    assert count_examples(globex.id) == 0

    gone = %{ids | "span_id" => hex_id(8)}

    assert {true, @span_gone} =
             call_tool(conn, "add_span_to_dataset", Map.put(gone, "dataset_id", acme.id))

    assert {true, @span_gone} =
             call_tool(conn, "add_span_to_dataset", Map.put(gone, "dataset_name", "never"))

    assert {:error, :not_found} = Datasets.get_dataset_by_name("acme", "never", config: config())
    assert count_examples(acme.id) == 1
  end

  # AC-1.20.4: the root pruned after the span was found leaves the span in no scope, so it
  # is in another scope than the dataset (G14: MCP has no page to reload).
  test "add_span_to_dataset: a pruned root is a scope mismatch and writes nothing",
       %{conn: conn} do
    [root, child] = trace(spans: 2)
    store!([%{root | scope: "acme"}, child])
    acme = dataset!(scope: "acme")
    Repo.delete_all(from(s in Cupel.Span, where: s.span_id == ^root.span_id))

    args = %{"trace_id" => root.trace_id, "span_id" => child.span_id, "dataset_id" => acme.id}
    assert {true, @other_scope} = call_tool(viewer(conn, :all), "add_span_to_dataset", args)
    assert count_examples(acme.id) == 0
  end

  # G14: a viewer who sees every scope names a dataset of another scope than the span's. The
  # dashboard's "trace changed since the page loaded" text means nothing over MCP.
  test "add_span_to_dataset: a dataset in another scope is refused with MCP's own text",
       %{conn: conn} do
    [span] = store!([span(scope: "acme")])
    globex = dataset!(scope: "globex")
    args = %{"trace_id" => span.trace_id, "span_id" => span.span_id, "dataset_id" => globex.id}

    assert {true, @other_scope} = call_tool(viewer(conn, :all), "add_span_to_dataset", args)
    refute @other_scope == @trace_changed
    assert count_examples(globex.id) == 0
  end

  # G16 (AC-1.20.4: the copy writes nothing): the span pruned, or its root pruned, after the
  # tool read its scope and before the copy. The new dataset is rolled back with the copy.
  test "add_span_to_dataset by name: a copy that fails leaves no new dataset", %{conn: conn} do
    [span] = store!([span(scope: "acme")])
    [root, child] = trace(spans: 2)
    store!([%{root | scope: "acme"}, child])

    conn = viewer(conn, :all, %{repo: PruneOnDatasetInsertRepo})

    Process.put(:prune_on_dataset_insert, span.span_id)
    args = %{"trace_id" => span.trace_id, "span_id" => span.span_id, "dataset_name" => "gone"}
    assert {true, @span_gone} = call_tool(conn, "add_span_to_dataset", args)
    assert {:error, :not_found} = Datasets.get_dataset_by_name("acme", "gone", config: config())

    Process.put(:prune_on_dataset_insert, root.span_id)
    args = %{"trace_id" => root.trace_id, "span_id" => child.span_id, "dataset_name" => "moved"}
    assert {true, @other_scope} = call_tool(conn, "add_span_to_dataset", args)
    assert {:error, :not_found} = Datasets.get_dataset_by_name("acme", "moved", config: config())
  end

  # AC-1.20.3: a span with no scope makes one nil-scope dataset by name, never two; a span
  # outside the viewer's scopes creates nothing.
  test "add_span_to_dataset by name: nil scope once, a hidden span creates nothing",
       %{conn: conn} do
    [plain] = store!([span(scope: nil)])
    [hidden] = store!([span(scope: "globex")])
    args = %{"trace_id" => plain.trace_id, "span_id" => plain.span_id, "dataset_name" => "n"}

    assert {false, %{"dataset_id" => id, "outcome" => "created"}} =
             call_tool(viewer(conn, :all), "add_span_to_dataset", args)

    assert {false, %{"dataset_id" => ^id, "outcome" => "existing"}} =
             call_tool(viewer(build_conn(), :all), "add_span_to_dataset", args)

    assert {:ok, %{id: ^id, scope: nil}} =
             Datasets.get_dataset_by_name(nil, "n", config: config())

    args = %{"trace_id" => hidden.trace_id, "span_id" => hidden.span_id, "dataset_name" => "h"}

    assert {true, @span_gone} =
             call_tool(viewer(build_conn(), ["acme"]), "add_span_to_dataset", args)

    assert {:error, :not_found} = Datasets.get_dataset_by_name("globex", "h", config: config())
  end

  # AC-1.20.3: exactly one of dataset_id and dataset_name; a blank name is refused.
  test "add_span_to_dataset: argument errors", %{conn: conn} do
    conn = viewer(conn, :all)
    ids = %{"trace_id" => hex_id(16), "span_id" => hex_id(8)}

    assert {true, "Give dataset_id or dataset_name."} =
             call_tool(conn, "add_span_to_dataset", ids)

    assert {true, "Give dataset_id or dataset_name, not both."} =
             call_tool(
               conn,
               "add_span_to_dataset",
               Map.merge(ids, %{"dataset_id" => 1, "dataset_name" => "x"})
             )

    assert {true, "Invalid argument dataset_name: must not be blank."} =
             call_tool(conn, "add_span_to_dataset", Map.put(ids, "dataset_name", "  "))

    assert {true, "Missing argument span_id."} =
             call_tool(conn, "add_span_to_dataset", %{"trace_id" => "t", "dataset_id" => 1})
  end

  # Failure mode partition: an unreachable database is the store-error text, never a 500.
  test "an unreachable database is a tool error and writes nothing", %{conn: conn} do
    [span] = store!([span(scope: "acme")])
    acme = dataset!(scope: "acme")
    conn = viewer(conn, :all, %{repo: Cupel.Test.WriteFailingRepo})

    args = %{"trace_id" => span.trace_id, "span_id" => span.span_id, "dataset_id" => acme.id}
    assert {true, @unavailable} = call_tool(conn, "add_span_to_dataset", args)
    assert count_examples(acme.id) == 0

    conn = viewer(build_conn(), :all, %{repo: Cupel.Test.FailingRepo})

    for {tool, args} <- [
          {"list_datasets", %{}},
          {"list_experiments", %{}},
          {"experiment_summary", %{"experiment_id" => 1}},
          {"compare_experiments", %{"a_id" => 1, "b_id" => 2}}
        ] do
      assert {true, @unavailable} = call_tool(conn, tool, args)
    end
  end

  describe "summary and compare" do
    # One dataset of 5 examples; a and b differ on examples 2 and 4; c on another dataset.
    setup do
      dataset = dataset!(scope: "acme")
      examples = examples!(dataset, 5)
      a = experiment!(dataset, name: "a", finished_at: DateTime.utc_now())
      b = experiment!(dataset, name: "b")

      for {example, i} <- Enum.with_index(examples, 1) do
        result!(a, example, output: %{"value" => "out-a#{i}"}, scores: score(1.0))
        b_score = if i in [2, 4], do: 0.0, else: 1.0
        result!(b, example, output: %{"value" => "out-b#{i}"}, scores: score(b_score))
      end

      other = dataset!(scope: "acme")
      c = experiment!(other, name: "c")
      hidden = experiment!(dataset!(scope: "globex"), name: "hidden")

      %{dataset: dataset, examples: examples, a: a, b: b, c: c, hidden: hidden}
    end

    # TC-1.20.3 (AC-1.20.6)
    test "experiment_summary matches Cupel.Evals.summary/2", %{conn: conn, a: a, b: b} = ctx do
      conn = viewer(conn, ["acme"])

      for id <- [a, b] do
        {:ok, summary} = Evals.summary(id, config: config())
        assert {false, payload} = call_tool(conn, "experiment_summary", %{"experiment_id" => id})

        assert payload["examples"] == summary.examples
        assert payload["done"] == summary.done
        assert payload["errors"] == summary.errors
        assert payload["timeouts"] == summary.timeouts

        assert payload["means"] ==
                 Map.new(summary.means, fn {name, {mean, n}} ->
                   {name, %{"mean" => mean, "scored" => n}}
                 end)
      end

      assert {false, %{"means" => %{"exact_match" => %{"mean" => 0.6, "scored" => 5}}}} =
               call_tool(conn, "experiment_summary", %{"experiment_id" => b})

      assert {false, %{"status" => "finished"}} =
               call_tool(conn, "experiment_summary", %{"experiment_id" => a})

      assert {true, @no_experiment} =
               call_tool(conn, "experiment_summary", %{"experiment_id" => ctx.hidden})
    end

    # TC-1.20.3 (AC-1.20.7)
    test "compare_experiments: changed rows only, all rows, other dataset", ctx do
      %{conn: conn, a: a, b: b, c: c, examples: examples} = ctx
      conn = viewer(conn, ["acme"], %{mcp_include_content: true})
      [_, e2, _, e4, _] = examples

      assert {false, %{"rows" => rows, "total" => 2}} =
               call_tool(conn, "compare_experiments", %{"a_id" => a, "b_id" => b})

      assert Enum.map(rows, & &1["example_id"]) == [e2.id, e4.id]
      [row | _] = rows
      assert row["input"] == %{"q" => "q2"}
      assert row["expected"] == "a2"
      assert row["a"]["output"] == "out-a2"
      assert row["b"]["output"] == "out-b2"
      assert row["a"]["scores"]["exact_match"]["score"] == 1.0
      assert row["b"]["scores"]["exact_match"]["score"] == 0.0

      assert {false, %{"rows" => rows, "total" => 5}} =
               call_tool(conn, "compare_experiments", %{
                 "a_id" => a,
                 "b_id" => b,
                 "only_changed" => false
               })

      assert length(rows) == 5

      assert {true, @different} =
               call_tool(conn, "compare_experiments", %{"a_id" => a, "b_id" => c})

      assert {true, @no_experiment} =
               call_tool(conn, "compare_experiments", %{"a_id" => a, "b_id" => ctx.hidden})

      assert {true, "Invalid argument only_changed: must be a boolean."} =
               call_tool(conn, "compare_experiments", %{
                 "a_id" => a,
                 "b_id" => b,
                 "only_changed" => "yes"
               })
    end

    # AC-1.20.7: content is omitted unless mcp_include_content is true (the default false).
    test "compare_experiments omits content by default", %{conn: conn, a: a, b: b} do
      assert {false, %{"rows" => [row | _]}} =
               conn
               |> viewer(:all)
               |> call_tool("compare_experiments", %{"a_id" => a, "b_id" => b})

      assert row["input"] == @omitted
      assert row["expected"] == @omitted
      assert row["a"]["output"] == @omitted
      assert row["b"]["output"] == @omitted
      assert row["b"]["scores"]["exact_match"]["score"] == 0.0
    end

    # Technical note: compare pages 200 examples at a time until it has `limit` changed rows
    # or the dataset ends, so a change past the first page is found.
    test "compare_experiments reads past the first 200 examples", %{conn: conn} do
      dataset = dataset!(scope: "acme")
      examples = examples!(dataset, 205)
      x = experiment!(dataset, name: "x")
      y = experiment!(dataset, name: "y")
      changed = Enum.at(examples, 202)

      for example <- examples do
        result!(x, example, scores: score(1.0))
        result!(y, example, scores: score(if example == changed, do: 0.0, else: 1.0))
      end

      assert {false, %{"rows" => [row], "total" => 1} = payload} =
               conn
               |> viewer(:all)
               |> call_tool("compare_experiments", %{"a_id" => x, "b_id" => y})

      assert row["example_id"] == changed.id
      refute Map.has_key?(payload, "more")
    end

    # Technical note: a scorer on one side only counts as changed; limit caps the rows.
    test "compare_experiments: one-sided scorers, missing results, limit",
         %{conn: conn, dataset: dataset, examples: [e1, e2 | _]} do
      x = experiment!(dataset, name: "x")
      y = experiment!(dataset, name: "y")
      result!(x, e1, scores: score(1.0))
      result!(y, e1, scores: Map.put(score(1.0), "contains", %{"score" => 1.0}))
      # e2: a result on x only, with a score.
      result!(x, e2, scores: score(0.5))
      conn = viewer(conn, :all)

      assert {false, %{"rows" => rows, "total" => 2}} =
               call_tool(conn, "compare_experiments", %{"a_id" => x, "b_id" => y})

      assert Enum.map(rows, & &1["example_id"]) == [e1.id, e2.id]
      assert Enum.at(rows, 1)["b"] == nil

      assert {false, %{"rows" => [only], "total" => 1, "next_after" => next}} =
               call_tool(conn, "compare_experiments", %{"a_id" => x, "b_id" => y, "limit" => 1})

      assert only["example_id"] == e1.id
      assert next == e1.id

      # r#8: the cursor continues where the call stopped. e3 to e5 follow e2 with no result,
      # so the second call stopped before the end too; the third reads to the end and has
      # no cursor.
      args = %{"a_id" => x, "b_id" => y, "limit" => 1}

      assert {false, %{"rows" => [second], "total" => 1, "next_after" => next}} =
               call_tool(conn, "compare_experiments", Map.put(args, "after", next))

      assert second["example_id"] == e2.id
      assert next == e2.id

      assert {false, %{"rows" => [], "total" => 0} = payload} =
               call_tool(conn, "compare_experiments", Map.put(args, "after", next))

      refute Map.has_key?(payload, "next_after")
      refute Map.has_key?(payload, "more")
    end

    # r#8: a call that returns `limit` rows on a full page with nothing after it gives no
    # cursor: the next_after field only appears when an example past the scan exists.
    test "compare_experiments: no cursor when the last example is the last changed one",
         %{conn: conn} do
      dataset = dataset!(scope: "acme")
      examples = bulk_examples!(dataset, 200)
      x = experiment!(dataset, name: "x")
      y = experiment!(dataset, name: "y")
      last = List.last(examples)
      bulk_results!(x, examples, fn _ -> score(1.0) end)
      bulk_results!(y, examples, fn id -> score(if id == last, do: 0.0, else: 1.0) end)

      assert {false, %{"rows" => [row], "total" => 1} = payload} =
               conn
               |> viewer(:all)
               |> call_tool("compare_experiments", %{"a_id" => x, "b_id" => y, "limit" => 1})

      assert row["example_id"] == last
      refute Map.has_key?(payload, "next_after")
      refute Map.has_key?(payload, "more")
    end

    # r#6: one call scans a bounded number of examples (5 reads of 200) by keyset, and
    # returns a cursor to continue from when it stops before the dataset's end.
    test "compare_experiments: the scan per call is bounded and continues by cursor",
         %{conn: conn} do
      dataset = dataset!(scope: "acme")
      examples = bulk_examples!(dataset, 1_200)
      x = experiment!(dataset, name: "x")
      y = experiment!(dataset, name: "y")
      changed = List.last(examples)
      bulk_results!(x, examples, fn _ -> score(1.0) end)
      bulk_results!(y, examples, fn id -> score(if id == changed, do: 0.0, else: 1.0) end)
      conn = viewer(conn, :all)
      args = %{"a_id" => x, "b_id" => y}

      handler = "compare-reads-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:cupel, :test, :repo, :query],
        fn _event, _measurements, %{source: source}, _ ->
          if self() == test_pid, do: send(test_pid, {:read, handler, source})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {false, %{"rows" => [], "total" => 0, "next_after" => next}} =
               call_tool(conn, "compare_experiments", args)

      assert next == Enum.at(examples, 5 * 199 - 1)
      # Five example pages, and the experiment pair is checked once per call, not per page.
      assert reads(handler) == %{"cupel_examples" => 5, "cupel_experiments" => 1}

      assert {false, %{"rows" => [row], "total" => 1} = payload} =
               call_tool(conn, "compare_experiments", Map.put(args, "after", next))

      assert row["example_id"] == changed
      refute Map.has_key?(payload, "next_after")

      assert {true, "Invalid argument after: must be an integer of at least 0."} =
               call_tool(conn, "compare_experiments", Map.put(args, "after", -1))
    end

    # r#7: with mcp_include_content false the stored error text and the scorers' details
    # and error texts are omitted too: they are built from the task's output.
    test "compare_experiments omits error text and score details without content",
         %{conn: conn, dataset: dataset, examples: [e1, e2 | _]} do
      x = experiment!(dataset, name: "x")
      y = experiment!(dataset, name: "y")
      secret = "output is not JSON-encodable: {:patient, \"Jane Doe\"}"

      result!(x, e1,
        scores: %{"judge" => %{"score" => 1.0, "details" => %{"reason" => "Jane Doe is right"}}}
      )

      result!(y, e1, status: :error, output: nil, error: secret, scores: %{})
      result!(x, e2, scores: %{"judge" => %{"error" => "scorer returned {:bad, \"Jane Doe\"}"}})
      result!(y, e2, scores: score(1.0))

      assert {false, %{"rows" => [r1, r2]}} =
               conn
               |> viewer(:all)
               |> call_tool("compare_experiments", %{"a_id" => x, "b_id" => y})

      assert r1["b"]["status"] == "error"
      assert r1["b"]["error"] == @omitted
      assert r1["a"]["error"] == nil
      assert r1["a"]["scores"] == %{"judge" => %{"score" => 1.0, "details" => @omitted}}
      assert r2["a"]["scores"] == %{"judge" => %{"error" => @omitted}}
      assert r2["b"]["scores"]["exact_match"] == %{"score" => 1.0, "details" => @omitted}

      assert {false, %{"rows" => [r1, r2]}} =
               build_conn()
               |> viewer(:all, %{mcp_include_content: true})
               |> call_tool("compare_experiments", %{"a_id" => x, "b_id" => y})

      assert r1["b"]["error"] == secret
      assert r1["a"]["scores"]["judge"]["details"] == %{"reason" => "Jane Doe is right"}
      assert r2["a"]["scores"]["judge"]["error"] =~ "Jane Doe"
    end
  end

  # Examples inserted in one statement, returning their ids in id order.
  defp bulk_examples!(dataset, n) do
    now = DateTime.utc_now()

    rows =
      for i <- 1..n do
        %{
          dataset_id: dataset.id,
          input: %{"q" => "q#{i}"},
          expected: %{"value" => "a#{i}"},
          metadata: %{},
          inserted_at: now,
          updated_at: now
        }
      end

    {^n, ids} = Repo.insert_all(Cupel.Example, rows, returning: [:id])
    ids |> Enum.map(& &1.id) |> Enum.sort()
  end

  defp bulk_results!(experiment_id, example_ids, scores_fun) do
    rows =
      Enum.map(example_ids, fn id ->
        result(experiment_id: experiment_id, example_id: id, scores: scores_fun.(id))
      end)

    Repo.insert_all(Result, rows)
  end

  # Queries the test process ran since the last call, counted by source table.
  defp reads(handler, counts \\ %{}) do
    receive do
      {:read, ^handler, source} -> reads(handler, Map.update(counts, source, 1, &(&1 + 1)))
    after
      0 -> counts
    end
  end
end
