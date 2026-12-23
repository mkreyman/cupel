defmodule Cupel.StoreTraceListTest do
  # The Store additions US-1.11 owns: the :name filter and trace_totals/2.
  use Cupel.DataCase, async: true

  alias Cupel.Store

  setup do
    %{cfg: config([])}
  end

  defp insert!(spans, cfg) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: cfg)
    spans
  end

  defp names({:ok, spans}), do: spans |> Enum.map(& &1.name) |> Enum.sort()

  describe ":name filter" do
    # TC-1.11.5 (AC-1.11.3): root name contains, case-insensitive, wildcards literal
    test "matches a case-insensitive substring of the root's name", %{cfg: cfg} do
      for name <- ["Ticket Creator", "ticketing", "Billing", "100% done", "a_b", "a\\b", "axb"] do
        insert!([span(name: name)], cfg)
      end

      # A child's name never makes its trace match.
      [root, child] = trace(spans: 2)
      insert!([root, %{child | name: "ticket child"}], cfg)

      assert names(Store.list_traces(config: cfg, name: "TICKET")) == [
               "Ticket Creator",
               "ticketing"
             ]

      assert names(Store.list_traces(config: cfg, name: "%")) == ["100% done"]
      assert names(Store.list_traces(config: cfg, name: "_")) == ["a_b"]
      assert names(Store.list_traces(config: cfg, name: "\\")) == ["a\\b"]
      assert Store.count_traces(config: cfg, name: "ticket") == {:ok, 2}
      assert {:ok, 8} = Store.count_traces(config: cfg, name: "")
      assert {:ok, 8} = Store.count_traces(config: cfg, name: nil)
    end
  end

  describe "trace_totals/2" do
    # TC-1.11.3 (AC-1.11.1)
    test "models, tokens, cost and error per trace", %{cfg: cfg} do
      [root, llm, tool] = trace(spans: 3, scope: "acme")

      insert!(
        [
          %{root | kind: :agent},
          %{
            llm
            | model: "claude-sonnet-4-5",
              input_tokens: 1200,
              output_tokens: 300,
              cost: Decimal.new("0.0123")
          },
          %{tool | kind: :tool, status: :error}
        ],
        cfg
      )

      [other_root, other_child] = trace(spans: 2)

      insert!(
        [
          %{other_root | model: "gpt-4o", input_tokens: 5},
          %{other_child | model: "claude-sonnet-4-5", output_tokens: 7}
        ],
        cfg
      )

      assert {:ok, totals} =
               Store.trace_totals([root.trace_id, other_root.trace_id, "missing"], config: cfg)

      assert totals[root.trace_id] == %{
               models: ["claude-sonnet-4-5"],
               total_tokens: 1500,
               cost: Decimal.new("0.0123000000"),
               unpriced_calls: 0,
               error?: true
             }

      assert totals[other_root.trace_id] == %{
               models: ["claude-sonnet-4-5", "gpt-4o"],
               total_tokens: 12,
               cost: nil,
               unpriced_calls: 2,
               error?: false
             }

      refute Map.has_key?(totals, "missing")
      assert Store.trace_totals([], config: cfg) == {:ok, %{}}
    end

    # TC-1.11.4 (AC-1.11.2): totals count only the spans the viewer can see
    test "counts only spans in the viewer's scopes", %{cfg: cfg} do
      [root, own, foreign, inherited] = trace(spans: 4, scope: "acme")

      insert!(
        [
          root,
          %{own | input_tokens: 10, cost: Decimal.new("1")},
          %{
            foreign
            | scope: "globex",
              input_tokens: 500,
              model: "secret",
              cost: Decimal.new("9")
          },
          %{inherited | scope: nil, output_tokens: 3}
        ],
        cfg
      )

      assert {:ok, %{} = totals} =
               Store.trace_totals([root.trace_id], config: cfg, scopes: ["acme"])

      assert %{total_tokens: 13, models: [], error?: false} = totals[root.trace_id]
      assert Decimal.equal?(totals[root.trace_id].cost, 1)

      assert {:ok, %{} = all} = Store.trace_totals([root.trace_id], config: cfg)
      assert all[root.trace_id].total_tokens == 513

      assert Store.trace_totals([root.trace_id], config: cfg, scopes: ["globex"]) ==
               {:ok,
                %{
                  root.trace_id => %{
                    models: ["secret"],
                    total_tokens: 500,
                    cost: Decimal.new("9.0000000000"),
                    unpriced_calls: 0,
                    error?: false
                  }
                }}

      assert Store.trace_totals([root.trace_id], config: cfg, scopes: []) == {:ok, %{}}
    end

    test "a database failure is an error tuple" do
      assert Store.trace_totals(["t"], config: config(repo: Cupel.Test.FailingRepo)) ==
               {:error, :unavailable}

      assert Store.trace_totals(["t"], config: config(repo: Cupel.Test.TimeoutRepo)) ==
               {:error, :timeout}
    end
  end
end
