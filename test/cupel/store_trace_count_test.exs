defmodule Cupel.StoreTraceCountTest do
  # Hardening #11 item 20: the trace list's count stops at a cap (a LIMIT subquery), so a
  # day of millions of roots never runs a full count past the dashboard timeout.
  use Cupel.DataCase, async: true

  alias Cupel.Store

  setup do
    cfg = config([])

    spans =
      for i <- 1..5 do
        span(%{
          scope: if(i <= 3, do: "a", else: "b"),
          started_at: DateTime.add(~U[2026-11-12 10:00:00Z], i)
        })
      end

    # A child span is not a trace.
    child = span(%{trace_id: hd(spans).trace_id, parent_span_id: hd(spans).span_id, scope: "a"})

    assert {:ok, %{invalid: 0}} = Store.insert_all([child | spans], config: cfg)
    %{cfg: cfg}
  end

  test "counts like count_traces/1 up to the cap, then answers cap + 1", %{cfg: cfg} do
    assert Store.count_traces_capped(config: cfg) == {:ok, 5}
    assert Store.count_traces_capped(config: cfg, cap: 5) == {:ok, 5}
    assert Store.count_traces_capped(config: cfg, cap: 4) == {:ok, 5}
    assert Store.count_traces_capped(config: cfg, cap: 2) == {:ok, 3}
  end

  test "takes the same filters and scopes as count_traces/1", %{cfg: cfg} do
    for opts <- [
          [scopes: ["a"]],
          [scope: "b"],
          [from: ~U[2026-11-12 10:00:03Z]],
          [scopes: []],
          [scopes: "a"],
          [model: "x\0"]
        ] do
      assert Store.count_traces_capped([config: cfg] ++ opts) ==
               Store.count_traces([config: cfg] ++ opts),
             inspect(opts)
    end

    # :limit and :offset are ignored, as by count_traces/1.
    assert Store.count_traces_capped(config: cfg, limit: 1, offset: 2) == {:ok, 5}
  end

  test "a bad cap falls back to the default", %{cfg: cfg} do
    assert Store.count_traces_capped(config: cfg, cap: 0) == {:ok, 5}
    assert Store.count_traces_capped(config: cfg, cap: "1") == {:ok, 5}
  end

  test "database failures are errors, never raises" do
    assert Store.count_traces_capped(config: config(repo: Cupel.Test.FailingRepo)) ==
             {:error, :unavailable}

    assert Store.count_traces_capped(config: config(repo: Cupel.Test.TimeoutRepo)) ==
             {:error, :timeout}
  end
end
