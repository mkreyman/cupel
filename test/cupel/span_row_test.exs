defmodule Cupel.SpanRowTest do
  use Cupel.DataCase, async: true

  alias Cupel.Span

  # TC-1.2.2
  test "the unique index stores a re-sent span once" do
    {:ok, row} = Span.to_row(span(%{}))
    opts = [on_conflict: :nothing, conflict_target: [:trace_id, :span_id]]

    assert {1, _} = Repo.insert_all(Span, [row], opts)
    assert {0, _} = Repo.insert_all(Span, [row], opts)
    assert Repo.aggregate(Span, :count) == 1
  end

  # TC-1.2.5
  test "list and string payloads round-trip through jsonb unchanged" do
    span =
      span(%{
        input: [%{"role" => "user", "content" => "hi"}],
        output: "plain text",
        attributes: %{"http.status" => 200, "nested" => %{"ok" => true}},
        cost: Decimal.new("0.0012345678"),
        input_tokens: 12,
        kind: :tool,
        status: :error,
        error: "boom"
      })

    {:ok, row} = Span.to_row(span)
    {1, _} = Repo.insert_all(Span, [row])

    stored = Repo.get_by!(Span, span_id: span.span_id)
    assert stored.input == [%{"role" => "user", "content" => "hi"}]
    assert stored.output == "plain text"
    assert stored.attributes == %{"http.status" => 200, "nested" => %{"ok" => true}}
    assert Decimal.equal?(stored.cost, "0.0012345678")
    assert stored.kind == :tool
    assert stored.status == :error
    assert stored.started_at == row.started_at
    assert %DateTime{} = stored.inserted_at
  end

  test "numbers, booleans and nil payloads round-trip" do
    span = span(%{input: 42, output: true})
    {:ok, row} = Span.to_row(span)
    {1, _} = Repo.insert_all(Span, [row])

    stored = Repo.get_by!(Span, span_id: span.span_id)
    assert stored.input == 42
    assert stored.output == true

    span = span(%{input: nil, output: false})
    {:ok, row} = Span.to_row(span)
    {1, _} = Repo.insert_all(Span, [row])
    stored = Repo.get_by!(Span, span_id: span.span_id)
    assert stored.input == nil
    assert stored.output == false
  end
end
