defmodule Cupel.DatasetLimitsTest do
  # Hardening #11 item 23: a dataset name over about 2.7 KB failed the unique index and was
  # reported as "unavailable", and an MCP client could create datasets of any size. Name,
  # description and scope are bounded in the changeset, before any query.
  use Cupel.DataCase, async: true

  alias Cupel.Datasets

  defp errors(cs, field) do
    cs
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r/%{(\w+)}/, msg, fn _, key -> to_string(opts[String.to_atom(key)]) end)
    end)
    |> Map.get(field, [])
  end

  test "a name of at most 200 characters, a description of at most 2,000" do
    down = config(repo: Cupel.Test.FailingRepo)
    name = String.duplicate("é", 201)

    assert {:error, cs} = Datasets.create_dataset(%{name: name}, config: down)
    assert errors(cs, :name) == ["should be at most 200 character(s)"]

    assert {:error, cs} =
             Datasets.create_dataset(%{name: "n", description: String.duplicate("d", 2_001)},
               config: down
             )

    assert errors(cs, :description) == ["should be at most 2000 character(s)"]

    # A name that would overflow the unique index is refused too, not "unavailable".
    assert {:error, %Ecto.Changeset{}} =
             Datasets.create_dataset(%{name: String.duplicate("x", 3_000)}, config: down)
  end

  test "a scope of at most 1,024 bytes" do
    down = config(repo: Cupel.Test.FailingRepo)

    assert {:error, cs} =
             Datasets.create_dataset(%{name: "n", scope: String.duplicate("é", 513)},
               config: down
             )

    assert errors(cs, :scope) == ["should be at most 1024 byte(s)"]
  end

  test "the longest name, description and scope are stored" do
    cfg = config([])

    attrs = %{
      name: String.duplicate("é", 200),
      description: String.duplicate("d", 2_000),
      scope: String.duplicate("s", 1_024)
    }

    assert {:ok, dataset} = Datasets.create_dataset(attrs, config: cfg)
    assert String.length(dataset.name) == 200
  end

  test "copying a span into a new dataset by name applies the same limits" do
    cfg = config([])
    [span] = trace(spans: 1, scope: "acme")
    assert {:ok, _} = Cupel.Store.insert_all([span], config: cfg)

    assert {:error, %Ecto.Changeset{} = cs} =
             Datasets.copy_span_to_named_dataset(
               "acme",
               String.duplicate("x", 201),
               span.trace_id,
               span.span_id,
               config: cfg
             )

    assert errors(cs, :name) == ["should be at most 200 character(s)"]
  end
end
