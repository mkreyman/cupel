defmodule Cupel.FixturesTest do
  use ExUnit.Case, async: true

  import Cupel.Fixtures

  @span_keys ~w(trace_id span_id parent_span_id scope kind name model provider input output
                input_tokens output_tokens cache_read_tokens cache_write_tokens cost status error started_at duration_us attributes)a

  # TC-1.1.4
  test "trace/1 builds one root and its children under one trace id" do
    spans = trace(spans: 3)
    assert length(spans) == 3

    [trace_id] = spans |> Enum.map(& &1.trace_id) |> Enum.uniq()
    assert trace_id =~ ~r/\A[0-9a-f]{32}\z/

    assert [root] = Enum.filter(spans, &is_nil(&1.parent_span_id))
    assert root.span_id =~ ~r/\A[0-9a-f]{16}\z/

    for child <- spans -- [root] do
      assert child.parent_span_id == root.span_id
    end

    for span <- spans do
      assert span |> Map.keys() |> Enum.sort() == Enum.sort(@span_keys)
    end
  end

  test "span/1 applies overrides" do
    span = span(kind: :tool, scope: "tenant-a")
    assert span.kind == :tool
    assert span.scope == "tenant-a"
    assert span.status == :ok
    assert span.attributes == %{}
  end

  test "dataset/1 and example/1 build attribute maps with unique values and overrides" do
    a = dataset()
    b = dataset(scope: "t1")
    assert a.name != b.name
    assert {a.scope, a.description, b.scope} == {nil, nil, "t1"}

    ex = example(metadata: %{"k" => 1})
    assert %{input: %{}, expected: %{"value" => _}, metadata: %{"k" => 1}} = ex
    assert example().input != example().input
  end

  test "config/1 merges overrides over the test repo" do
    assert config().repo == Cupel.Test.Repo
    assert config(repo: Other).repo == Other
  end
end
