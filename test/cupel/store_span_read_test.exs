defmodule Cupel.StoreSpanReadTest do
  # Hardening #11 item 18: the trace detail tree reads summary columns
  # (get_trace/2 with content: false) and the selected span whole (get_span/3).
  use Cupel.DataCase, async: true

  alias Cupel.Store

  setup do
    cfg = config([])
    root = span(%{scope: "tenant-a", started_at: ~U[2026-11-12 10:00:00Z]})

    child =
      span(%{
        trace_id: root.trace_id,
        parent_span_id: root.span_id,
        scope: nil,
        status: :error,
        error: "boom",
        input: %{"q" => "hi"},
        output: %{"a" => "there"},
        attributes: %{"k" => "v"},
        model: "m",
        started_at: ~U[2026-11-12 10:00:01Z]
      })

    other =
      span(%{trace_id: root.trace_id, scope: "tenant-b", started_at: ~U[2026-11-12 10:00:02Z]})

    assert {:ok, %{invalid: 0}} = Store.insert_all([root, child, other], config: cfg)
    %{cfg: cfg, root: root, child: child, other: other}
  end

  describe "get_trace/2 with content: false" do
    test "reads no content column", %{cfg: cfg, root: root, child: child} do
      assert {:ok, %{spans: [_, summary, _]}} =
               Store.get_trace(root.trace_id, config: cfg, content: false)

      assert summary.span_id == child.span_id
      assert {summary.input, summary.output, summary.error} == {nil, nil, nil}
      assert summary.attributes == %{}

      # Every summary column the tree and the panel read is there.
      assert {summary.parent_span_id, summary.status, summary.model, summary.name} ==
               {root.span_id, :error, "m", child.name}

      assert {:ok, %{spans: [_, full, _]}} = Store.get_trace(root.trace_id, config: cfg)
      assert {full.input, full.error} == {%{"q" => "hi"}, "boom"}
    end

    test "keeps the scope rule", %{cfg: cfg, root: root} do
      assert {:ok, %{spans: [_, _]}} =
               Store.get_trace(root.trace_id,
                 config: cfg,
                 scopes: ["tenant-a"],
                 content: false
               )
    end
  end

  describe "get_trace/2 with content: :errors" do
    test "keeps only the error, cut to 1,000 characters", %{cfg: cfg, root: root, child: child} do
      assert {:ok, %{spans: [_, summary, _]}} =
               Store.get_trace(root.trace_id, config: cfg, content: :errors)

      assert {summary.span_id, summary.error} == {child.span_id, "boom"}
      assert {summary.input, summary.output, summary.attributes} == {nil, nil, %{}}

      long = span(%{status: :error, error: String.duplicate("é", 3_000)})
      assert {:ok, %{invalid: 0}} = Store.insert_all([long], config: cfg)

      assert {:ok, %{spans: [cut]}} =
               Store.get_trace(long.trace_id, config: cfg, content: :errors)

      assert cut.error == String.duplicate("é", 1_000)
    end
  end

  describe "get_span/3" do
    test "reads one span with its content", %{cfg: cfg, root: root, child: child} do
      assert {:ok, span} = Store.get_span(root.trace_id, child.span_id, config: cfg)
      assert span.span_id == child.span_id
      assert {span.input, span.output, span.error} == {%{"q" => "hi"}, %{"a" => "there"}, "boom"}
      assert span.attributes == %{"k" => "v"}
    end

    test "applies the viewer's scopes to the effective scope", %{cfg: cfg} = ctx do
      only_a = [config: cfg, scopes: ["tenant-a"]]

      # The nil-scope child takes its root's scope.
      assert {:ok, _} = Store.get_span(ctx.root.trace_id, ctx.child.span_id, only_a)
      assert Store.get_span(ctx.root.trace_id, ctx.other.span_id, only_a) == {:error, :not_found}
      assert {:ok, _} = Store.get_span(ctx.root.trace_id, ctx.other.span_id, config: cfg)

      assert Store.get_span(ctx.root.trace_id, ctx.root.span_id, config: cfg, scopes: []) ==
               {:error, :not_found}

      assert Store.get_span(ctx.root.trace_id, ctx.root.span_id, config: cfg, scopes: "x") ==
               {:error, :not_found}
    end

    test "a missing, foreign or unstorable id is not found", %{cfg: cfg, root: root} = ctx do
      assert Store.get_span(root.trace_id, "ffffffffffffffff", config: cfg) ==
               {:error, :not_found}

      assert Store.get_span(hex_id(16), ctx.child.span_id, config: cfg) == {:error, :not_found}

      for bad <- ["x\0", <<0xFF>>] do
        assert Store.get_span(bad, root.span_id, config: cfg) == {:error, :not_found}
        assert Store.get_span(root.trace_id, bad, config: cfg) == {:error, :not_found}
      end

      assert Store.get_span(nil, root.span_id, config: cfg) == {:error, :not_found}
      assert Store.get_span(root.trace_id, 1, config: cfg) == {:error, :not_found}
    end

    test "database failures are errors, never raises", %{root: root} do
      assert Store.get_span(root.trace_id, root.span_id,
               config: config(repo: Cupel.Test.FailingRepo)
             ) == {:error, :unavailable}

      assert Store.get_span(root.trace_id, root.span_id,
               config: config(repo: Cupel.Test.TimeoutRepo)
             ) == {:error, :timeout}

      assert Store.get_span(root.trace_id, root.span_id) == {:error, :not_started}
    end
  end
end
