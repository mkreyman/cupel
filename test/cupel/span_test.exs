defmodule Cupel.SpanTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures

  alias Cupel.Span

  @insertable ~w(trace_id span_id parent_span_id scope kind name model provider input output
                 input_tokens output_tokens cache_read_tokens cache_write_tokens cost status error started_at duration_us attributes)a

  # TC-1.2.4
  describe "to_row/1" do
    test "accepts a fixture span and returns every insertable field" do
      span = span(%{model: "claude-sonnet-4-5", input_tokens: 10, cost: Decimal.new("0.01")})

      assert {:ok, row} = Span.to_row(span)
      assert row |> Map.keys() |> Enum.sort() == Enum.sort(@insertable)
      assert row.trace_id == span.trace_id
      assert row.kind == :llm
      assert row.status == :ok
      assert %DateTime{microsecond: {_, 6}} = row.started_at
    end

    test "names each invalid field" do
      assert Span.to_row(span(%{kind: :foo})) == {:error, {:invalid, :kind}}
      assert Span.to_row(span(%{trace_id: ""})) == {:error, {:invalid, :trace_id}}
      assert Span.to_row(span(%{status: :weird})) == {:error, {:invalid, :status}}
      assert Span.to_row(Map.delete(span(%{}), :started_at)) == {:error, {:invalid, :started_at}}
    end

    test "rejects a missing or blank span_id and name" do
      assert Span.to_row(Map.delete(span(%{}), :span_id)) == {:error, {:invalid, :span_id}}
      assert Span.to_row(span(%{span_id: "   "})) == {:error, {:invalid, :span_id}}
      assert Span.to_row(span(%{name: nil})) == {:error, {:invalid, :name}}
      assert Span.to_row(Map.delete(span(%{}), :trace_id)) == {:error, {:invalid, :trace_id}}
    end

    test "accepts every OpenInference kind and both statuses" do
      for kind <- ~w(llm tool agent chain retriever embedding other)a,
          status <- [:ok, :error] do
        assert {:ok, %{kind: ^kind, status: ^status}} =
                 Span.to_row(span(%{kind: kind, status: status}))
      end

      assert Span.to_row(span(%{kind: "llm"})) == {:error, {:invalid, :kind}}
    end

    test "rejects a started_at that is not a DateTime" do
      assert Span.to_row(span(%{started_at: ~N[2026-11-12 10:00:00]})) ==
               {:error, {:invalid, :started_at}}

      assert Span.to_row(span(%{started_at: "2026-11-12T10:00:00Z"})) ==
               {:error, {:invalid, :started_at}}
    end

    test "pads started_at to microseconds and shifts it to UTC" do
      {:ok, row} = Span.to_row(span(%{started_at: ~U[2026-11-12 10:00:00Z]}))
      assert row.started_at == ~U[2026-11-12 10:00:00.000000Z]

      offset = %DateTime{
        year: 2026,
        month: 11,
        day: 12,
        hour: 12,
        minute: 0,
        second: 0,
        microsecond: {456_789, 6},
        time_zone: "Etc/GMT-2",
        zone_abbr: "+02",
        utc_offset: 7200,
        std_offset: 0
      }

      {:ok, row} = Span.to_row(span(%{started_at: offset}))
      assert row.started_at == ~U[2026-11-12 10:00:00.456789Z]
    end

    test "rejects token counts and durations that are not non-negative integers in range" do
      assert Span.to_row(span(%{input_tokens: -1})) == {:error, {:invalid, :input_tokens}}
      assert Span.to_row(span(%{output_tokens: 1.5})) == {:error, {:invalid, :output_tokens}}

      assert Span.to_row(span(%{cache_read_tokens: -1})) ==
               {:error, {:invalid, :cache_read_tokens}}

      assert Span.to_row(span(%{cache_write_tokens: "9"})) ==
               {:error, {:invalid, :cache_write_tokens}}

      assert Span.to_row(span(%{input_tokens: 2_147_483_648})) ==
               {:error, {:invalid, :input_tokens}}

      assert Span.to_row(span(%{duration_us: -5})) == {:error, {:invalid, :duration_us}}

      assert {:ok, %{input_tokens: 0, duration_us: 12}} =
               Span.to_row(span(%{input_tokens: 0, duration_us: 12}))
    end

    test "rejects a cost that is not a finite Decimal numeric(20,10) can hold" do
      assert Span.to_row(span(%{cost: 0.5})) == {:error, {:invalid, :cost}}
      assert Span.to_row(span(%{cost: Decimal.new("NaN")})) == {:error, {:invalid, :cost}}

      assert Span.to_row(span(%{cost: Decimal.new("10000000000")})) ==
               {:error, {:invalid, :cost}}

      assert {:ok, %{cost: %Decimal{}}} = Span.to_row(span(%{cost: Decimal.new("9999999999.5")}))
    end

    test "rejects text a Postgres text column cannot store" do
      assert Span.to_row(span(%{name: "a" <> <<0>>})) == {:error, {:invalid, :name}}
      assert Span.to_row(span(%{model: <<255>>})) == {:error, {:invalid, :model}}
      assert Span.to_row(span(%{scope: :tenant})) == {:error, {:invalid, :scope}}
      assert Span.to_row(span(%{error: {:exit, :normal}})) == {:error, {:invalid, :error}}
    end

    test "rejects payloads jsonb cannot store" do
      assert Span.to_row(span(%{input: {:tuple}})) == {:error, {:invalid, :input}}
      assert Span.to_row(span(%{output: %{"a" => self()}})) == {:error, {:invalid, :output}}
      assert Span.to_row(span(%{input: ["x" <> <<0>>]})) == {:error, {:invalid, :input}}
      assert Span.to_row(span(%{attributes: [1, 2]})) == {:error, {:invalid, :attributes}}

      assert Span.to_row(span(%{attributes: %{"k" => <<255>>}})) ==
               {:error, {:invalid, :attributes}}
    end

    test "fills a missing attributes map and ignores unknown keys" do
      span = span(%{}) |> Map.delete(:attributes) |> Map.put(:extra, "ignored")
      assert {:ok, row} = Span.to_row(span)
      assert row.attributes == %{}
      refute Map.has_key?(row, :extra)
    end

    test "treats a missing optional field as nil" do
      span = Map.take(span(%{}), [:trace_id, :span_id, :kind, :name, :status, :started_at])
      assert {:ok, row} = Span.to_row(span)
      assert row.parent_span_id == nil
      assert row.input == nil
    end

    test "refuses a value that is not a map" do
      assert Span.to_row(nil) == {:error, {:invalid, :span}}
      assert Span.to_row(trace_id: "a") == {:error, {:invalid, :span}}
    end
  end
end
