defmodule Cupel.DatasetsTest do
  use Cupel.DataCase, async: true

  alias Cupel.Dataset
  alias Cupel.Datasets
  alias Cupel.Example
  alias Cupel.Store
  alias Cupel.Test.RepoErrors

  # Delegates to Cupel.Test.Repo, but its insert_all always reports a conflict and inserts
  # nothing, as when a concurrent delete_example removes the existing row between the
  # conflicting insert and the read that follows it.
  defmodule ConflictRepo do
    @moduledoc false
    alias Cupel.Test.Repo

    @spec one(term(), keyword()) :: term()
    def one(query, opts), do: Repo.one(query, opts)
    @spec all(term(), keyword()) :: term()
    def all(query, opts), do: Repo.all(query, opts)
    @spec insert_all(term(), list(), keyword()) :: {0, []}
    def insert_all(_schema, _rows, _opts), do: {0, []}
  end

  # Delegates to Cupel.Test.Repo, but deletes each row's dataset just before insert_all,
  # as a delete_dataset racing a copy between its dataset read and its insert (r#3).
  defmodule DatasetDeletedRepo do
    @moduledoc false
    import Ecto.Query, only: [from: 2]
    alias Cupel.Test.Repo

    @spec one(term(), keyword()) :: term()
    def one(query, opts), do: Repo.one(query, opts)
    @spec all(term(), keyword()) :: term()
    def all(query, opts), do: Repo.all(query, opts)

    @spec insert_all(term(), list(), keyword()) :: term()
    def insert_all(schema, rows, opts) do
      ids = Enum.map(rows, & &1.dataset_id)

      Repo.delete_all(
        from(d in Cupel.Dataset, where: d.id in ^ids),
        Keyword.take(opts, [:prefix])
      )

      Repo.insert_all(schema, rows, opts)
    end
  end

  setup do
    %{cfg: config([])}
  end

  defp create!(attrs, cfg) do
    assert {:ok, %Dataset{} = dataset} = Datasets.create_dataset(dataset(attrs), config: cfg)
    dataset
  end

  defp add!(dataset, cfg, attrs \\ []) do
    assert {:ok, %Example{} = example} =
             Datasets.add_example(dataset, example(attrs), config: cfg)

    example
  end

  defp store!(spans, cfg) do
    assert {:ok, %{invalid: 0}} = Store.insert_all(spans, config: cfg)
    spans
  end

  defp names({:ok, datasets}), do: Enum.map(datasets, & &1.name)

  defp name_errors(changeset),
    do: for({msg, _} <- Keyword.get_values(changeset.errors, :name), do: msg)

  # TC-1.13.2
  describe "create_dataset/2" do
    test "a name is unique per scope, nil scope counting as one scope", %{cfg: cfg} do
      assert {:ok, %Dataset{scope: "t1", name: "crud-tickets", description: "d"} = t1} =
               Datasets.create_dataset(%{scope: "t1", name: "crud-tickets", description: "d"},
                 config: cfg
               )

      assert is_integer(t1.id)

      assert {:error, %Ecto.Changeset{} = cs} =
               Datasets.create_dataset(%{scope: "t1", name: "crud-tickets"}, config: cfg)

      assert name_errors(cs) == ["has already been taken"]

      assert {:ok, %Dataset{scope: nil}} =
               Datasets.create_dataset(%{scope: nil, name: "crud-tickets"}, config: cfg)

      assert {:error, cs} =
               Datasets.create_dataset(%{scope: nil, name: "crud-tickets"}, config: cfg)

      assert name_errors(cs) == ["has already been taken"]

      assert {:ok, %Dataset{scope: "t2"}} =
               Datasets.create_dataset(%{scope: "t2", name: "crud-tickets"}, config: cfg)
    end

    test "refuses a missing name and text Postgres would refuse, without a query" do
      down = config(repo: Cupel.Test.FailingRepo)

      assert {:error, cs} = Datasets.create_dataset(%{scope: "t1"}, config: down)
      assert name_errors(cs) == ["can't be blank"]

      assert {:error, cs} = Datasets.create_dataset(%{name: "a" <> <<0>>}, config: down)
      assert name_errors(cs) == ["is invalid"]

      assert {:error, cs} =
               Datasets.create_dataset(%{name: "ok", scope: <<0xFF>>, description: <<0>>},
                 config: down
               )

      assert Keyword.has_key?(cs.errors, :scope)
      assert Keyword.has_key?(cs.errors, :description)
    end

    test "refuses an empty-string scope, which the unique index would equate with nil" do
      down = config(repo: Cupel.Test.FailingRepo)
      assert {:error, cs} = Datasets.create_dataset(%{name: "x", scope: ""}, config: down)
      assert Keyword.has_key?(cs.errors, :scope)
    end

    test "a viewer restricted to scopes creates only inside them", %{cfg: cfg} do
      assert {:error, cs} =
               Datasets.create_dataset(%{scope: "t2", name: "x"}, config: cfg, scopes: ["t1"])

      assert Keyword.has_key?(cs.errors, :scope)

      assert {:error, _} =
               Datasets.create_dataset(%{scope: nil, name: "x"}, config: cfg, scopes: ["t1"])

      assert {:ok, %Dataset{scope: "t1"}} =
               Datasets.create_dataset(%{scope: "t1", name: "x"}, config: cfg, scopes: ["t1"])

      assert {:ok, 1} = Datasets.count_datasets(config: cfg)
    end
  end

  # TC-1.13.3
  describe "list_datasets/1 and count_datasets/1" do
    test "pages 51 datasets newest first with example counts", %{cfg: cfg} do
      created = for i <- 1..51, do: create!([name: "ds-#{i}"], cfg)
      newest = List.last(created)
      for _ <- 1..3, do: add!(newest, cfg)

      assert {:ok, page1} = Datasets.list_datasets(config: cfg)
      assert length(page1) == 50
      assert hd(page1).id == newest.id
      assert hd(page1).example_count == 3
      assert Enum.all?(tl(page1), &(&1.example_count == 0))

      assert Enum.map(page1, & &1.id) ==
               created |> Enum.reverse() |> Enum.take(50) |> Enum.map(& &1.id)

      assert {:ok, [last]} = Datasets.list_datasets(config: cfg, offset: 50)
      assert last.id == hd(created).id

      assert {:ok, 51} = Datasets.count_datasets(config: cfg)
      assert {:ok, [_, _]} = Datasets.list_datasets(config: cfg, limit: 2)
      assert {:ok, 51} = Datasets.count_datasets(config: cfg, limit: 2, offset: 50)
    end

    test "caps a page at 200 and ignores a bad limit or offset", %{cfg: cfg} do
      for i <- 1..3, do: create!([name: "c-#{i}"], cfg)
      assert {:ok, ds} = Datasets.list_datasets(config: cfg, limit: -1, offset: "x")
      assert length(ds) == 3
    end
  end

  # TC-1.13.4
  describe "scopes" do
    setup %{cfg: cfg} do
      a = create!([scope: "t1", name: "a"], cfg)
      b = create!([scope: "t2", name: "b"], cfg)
      n = create!([scope: nil, name: "n"], cfg)
      %{a: a, b: b, n: n, ea: add!(a, cfg), eb: add!(b, cfg), en: add!(n, cfg)}
    end

    test "a dataset in another scope is never returned or changed", %{cfg: cfg} = ctx do
      %{a: a, b: b, eb: eb} = ctx
      t1 = [config: cfg, scopes: ["t1"]]

      assert names(Datasets.list_datasets(t1)) == ["a"]
      assert {:ok, 1} = Datasets.count_datasets(t1)

      assert {:error, :not_found} = Datasets.get_dataset(b.id, t1)
      assert {:error, :not_found} = Datasets.get_dataset_by_name("t2", "b", t1)
      assert {:ok, %Dataset{id: id}} = Datasets.get_dataset(a.id, t1)
      assert id == a.id
      assert {:ok, %Dataset{id: ^id}} = Datasets.get_dataset_by_name("t1", "a", t1)

      assert {:ok, []} = Datasets.list_examples(b.id, t1)
      assert {:ok, 0} = Datasets.count_examples(b.id, t1)

      assert {:error, :not_found} = Datasets.delete_example(eb.id, t1)
      assert {:ok, 1} = Datasets.count_examples(b.id, config: cfg, scopes: :all)

      assert {:error, :not_found} = Datasets.add_example(b, example(), t1)
      assert {:ok, 1} = Datasets.count_examples(b.id, config: cfg)

      assert Enum.sort(names(Datasets.list_datasets(config: cfg, scopes: :all))) == [
               "a",
               "b",
               "n"
             ]
    end

    test "nil-scope datasets are reached only under :all", %{cfg: cfg, n: n, en: en} do
      assert {:ok, []} = Datasets.list_datasets(config: cfg, scopes: [nil])
      assert {:ok, 0} = Datasets.count_datasets(config: cfg, scopes: [nil])
      assert names(Datasets.list_datasets(config: cfg, scopes: :all, scope: nil)) == ["n"]
      assert {:ok, 1} = Datasets.count_datasets(config: cfg, scopes: :all, scope: nil)
      refute "n" in names(Datasets.list_datasets(config: cfg, scopes: ["t1"]))

      # A nil filter narrows, never widens: under a list it finds nothing.
      assert {:ok, []} = Datasets.list_datasets(config: cfg, scopes: ["t1"], scope: nil)

      assert {:error, :not_found} = Datasets.get_dataset(n.id, config: cfg, scopes: ["t1"])

      assert {:error, :not_found} =
               Datasets.get_dataset_by_name(nil, "n", config: cfg, scopes: [nil])

      assert {:ok, %Dataset{}} = Datasets.get_dataset_by_name(nil, "n", config: cfg)
      assert {:error, :not_found} = Datasets.delete_example(en.id, config: cfg, scopes: ["t1"])
    end

    test "a scope filter string narrows within the visible scopes", %{cfg: cfg} do
      assert names(Datasets.list_datasets(config: cfg, scope: "t2")) == ["b"]
      assert {:ok, []} = Datasets.list_datasets(config: cfg, scopes: ["t1"], scope: "t2")
      assert {:ok, 0} = Datasets.count_datasets(config: cfg, scopes: ["t1"], scope: "t2")
    end

    test "an empty list or a scopes value that is not a list of strings shows nothing",
         %{cfg: cfg, a: a} do
      for scopes <- [[], ["t1", nil], "t1", [:t1]] do
        assert {:ok, []} = Datasets.list_datasets(config: cfg, scopes: scopes)
        assert {:ok, 0} = Datasets.count_datasets(config: cfg, scopes: scopes)
        assert {:error, :not_found} = Datasets.get_dataset(a.id, config: cfg, scopes: scopes)
        assert {:ok, []} = Datasets.list_examples(a.id, config: cfg, scopes: scopes)
      end
    end
  end

  # TC-1.13.5
  describe "add_example/3, list_examples/2, delete_example/2" do
    test "adds, pages oldest first and deletes once", %{cfg: cfg} do
      dataset = create!([], cfg)

      assert {:ok, %Example{source_trace_id: nil, source_span_id: nil} = first} =
               Datasets.add_example(
                 dataset,
                 %{input: %{"q" => "a"}, expected: %{"value" => "b"}, metadata: %{}},
                 config: cfg
               )

      assert first.dataset_id == dataset.id
      assert first.input == %{"q" => "a"}
      assert first.expected == %{"value" => "b"}
      second = add!(dataset, cfg)

      assert {:ok, [%Example{id: id}]} = Datasets.list_examples(dataset.id, config: cfg, limit: 1)
      assert id == first.id

      assert {:ok, [%Example{id: id2}]} =
               Datasets.list_examples(dataset.id, config: cfg, limit: 1, offset: 1)

      assert id2 == second.id
      assert {:ok, 2} = Datasets.count_examples(dataset.id, config: cfg)

      assert {:ok, %Example{id: ^id}} = Datasets.delete_example(first.id, config: cfg)
      assert {:error, :not_found} = Datasets.delete_example(first.id, config: cfg)
      assert {:ok, 1} = Datasets.count_examples(dataset.id, config: cfg)
    end

    test "hand-added examples never collide on the copy key", %{cfg: cfg} do
      dataset = create!([], cfg)
      add!(dataset, cfg, input: %{"same" => true})
      add!(dataset, cfg, input: %{"same" => true})
      assert {:ok, 2} = Datasets.count_examples(dataset.id, config: cfg)
    end

    test "input, expected and metadata default to empty maps", %{cfg: cfg} do
      dataset = create!([], cfg)

      assert {:ok, %Example{input: %{}, expected: %{}, metadata: %{}}} =
               Datasets.add_example(dataset, %{}, config: cfg)
    end

    test "refuses values that are not maps or that Postgres would refuse", %{cfg: cfg} do
      dataset = create!([], cfg)
      assert {:error, cs} = Datasets.add_example(dataset, %{input: "text"}, config: cfg)
      assert Keyword.has_key?(cs.errors, :input)

      assert {:error, cs} =
               Datasets.add_example(dataset, %{expected: %{"v" => "a" <> <<0>>}}, config: cfg)

      assert Keyword.has_key?(cs.errors, :expected)

      assert {:error, cs} =
               Datasets.add_example(dataset, %{metadata: %{"p" => self()}}, config: cfg)

      assert Keyword.has_key?(cs.errors, :metadata)
      assert {:ok, 0} = Datasets.count_examples(dataset.id, config: cfg)
    end

    # r#1: a struct casts as a :map but is stored as a jsonb scalar no :map field loads.
    test "refuses a struct as input, expected or metadata, so the dataset stays readable",
         %{cfg: cfg} do
      dataset = create!([], cfg)

      structs = [
        ~D[2026-11-12],
        ~U[2026-11-12 10:00:00Z],
        ~N[2026-11-12 10:00:00],
        ~T[10:00:00],
        Decimal.new("1.5")
      ]

      for value <- structs, field <- [:input, :expected, :metadata] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 Datasets.add_example(dataset, %{field => value}, config: cfg)

        assert Keyword.has_key?(cs.errors, field)
      end

      assert {:ok, 0} = Datasets.count_examples(dataset.id, config: cfg)
      assert {:ok, []} = Datasets.list_examples(dataset.id, config: cfg)
    end

    # r#2: an explicit nil passed cast and validate_change, then hit the NOT NULL column.
    test "refuses an explicit nil with a changeset, not :unavailable", %{cfg: cfg} do
      dataset = create!([], cfg)

      for field <- [:input, :expected, :metadata] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 Datasets.add_example(dataset, %{field => nil}, config: cfg)

        assert Keyword.has_key?(cs.errors, field)
      end

      assert {:ok, 0} = Datasets.count_examples(dataset.id, config: cfg)
    end

    test "a dataset that does not exist is :not_found", %{cfg: cfg} do
      assert {:error, :not_found} =
               Datasets.add_example(%Dataset{id: 999_999_999, scope: nil}, example(), config: cfg)
    end

    test "ids that cannot name a row are :not_found or empty without a query" do
      down = config(repo: Cupel.Test.FailingRepo)

      for id <- ["1", -1, 0, 9_223_372_036_854_775_808, nil, 1.5] do
        assert {:error, :not_found} = Datasets.get_dataset(id, config: down)
        assert {:error, :not_found} = Datasets.delete_example(id, config: down)
        assert {:ok, []} = Datasets.list_examples(id, config: down)
        assert {:ok, 0} = Datasets.count_examples(id, config: down)
        assert {:error, :not_found} = Datasets.copy_span_to_dataset(id, "t", "s", config: down)
      end

      assert {:error, :not_found} = Datasets.get_dataset_by_name(nil, "a" <> <<0>>, config: down)
      assert {:error, :not_found} = Datasets.get_dataset_by_name(<<0xFF>>, "a", config: down)
      assert {:error, :not_found} = Datasets.get_dataset_by_name(nil, 1, config: down)
      assert {:error, :not_found} = Datasets.add_example(:nope, example(), config: down)

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(1, "t" <> <<0>>, "s", config: down)

      assert {:error, :span_not_found} = Datasets.copy_span_to_dataset(1, "t", nil, config: down)
    end
  end

  # TC-1.13.6
  describe "copy_span_to_dataset/4" do
    test "copies stored input and output, wrapping what is not a map", %{cfg: cfg} do
      dataset = create!([], cfg)
      messages = [%{"role" => "user", "content" => "open a ticket"}]

      [span] =
        store!(
          [
            span(
              kind: :llm,
              model: "m1",
              name: "chat",
              input: %{"messages" => messages},
              output: "Ticket created"
            )
          ],
          cfg
        )

      assert {:ok, %Example{} = ex, :created} =
               Datasets.copy_span_to_dataset(dataset.id, span.trace_id, span.span_id, config: cfg)

      assert ex.dataset_id == dataset.id
      assert ex.input == %{"messages" => messages}
      assert ex.expected == %{"value" => "Ticket created"}
      assert ex.metadata == %{"model" => "m1", "name" => "chat", "kind" => "llm"}
      assert {ex.source_trace_id, ex.source_span_id} == {span.trace_id, span.span_id}

      [list_span] = store!([span(kind: :tool, name: "t", input: messages, output: nil)], cfg)

      assert {:ok, ex2, :created} =
               Datasets.copy_span_to_dataset(
                 dataset.id,
                 list_span.trace_id,
                 list_span.span_id,
                 config: cfg
               )

      assert ex2.input == %{"value" => messages}
      assert ex2.expected == %{"value" => nil}
      assert ex2.metadata == %{"model" => nil, "name" => "t", "kind" => "tool"}

      [num_span] = store!([span(input: 42, output: %{"ok" => true})], cfg)

      assert {:ok, ex3, :created} =
               Datasets.copy_span_to_dataset(dataset.id, num_span.trace_id, num_span.span_id,
                 config: cfg
               )

      assert ex3.input == %{"value" => 42}
      assert ex3.expected == %{"ok" => true}

      # What a later read returns matches what the copy returned.
      assert {:ok, listed} = Datasets.list_examples(dataset.id, config: cfg)
      assert Enum.map(listed, & &1.id) == [ex.id, ex2.id, ex3.id]
      assert hd(listed).input == ex.input
    end

    # TC-1.13.7
    test "two racing copies and a third leave one example", %{cfg: cfg} do
      dataset = create!([], cfg)
      [span] = store!([span(output: "x")], cfg)

      copy = fn ->
        Datasets.copy_span_to_dataset(dataset.id, span.trace_id, span.span_id, config: cfg)
      end

      results = [Task.async(copy), Task.async(copy)] |> Task.await_many()
      results = results ++ [copy.()]

      assert {:ok, 1} = Datasets.count_examples(dataset.id, config: cfg)
      assert [id] = results |> Enum.map(fn {:ok, ex, _} -> ex.id end) |> Enum.uniq()
      assert results |> Enum.map(&elem(&1, 2)) |> Enum.sort() == [:created, :existing, :existing]
      assert is_integer(id)
    end

    test "the same span copies into two datasets of one scope", %{cfg: cfg} do
      d1 = create!([], cfg)
      d2 = create!([], cfg)
      [span] = store!([span()], cfg)

      assert {:ok, e1, :created} =
               Datasets.copy_span_to_dataset(d1.id, span.trace_id, span.span_id, config: cfg)

      assert {:ok, e2, :created} =
               Datasets.copy_span_to_dataset(d2.id, span.trace_id, span.span_id, config: cfg)

      assert e1.id != e2.id
    end

    test "an existing row deleted between the conflict and the read is :not_found", %{cfg: cfg} do
      dataset = create!([], cfg)
      [span] = store!([span()], cfg)
      racy = config(repo: ConflictRepo)

      assert {:error, :not_found} =
               Datasets.copy_span_to_dataset(dataset.id, span.trace_id, span.span_id,
                 config: racy
               )
    end

    # r#3: the foreign key refuses the insert; that is :not_found, not :unavailable.
    test "a dataset deleted between its read and the insert is :not_found", %{cfg: cfg} do
      dataset = create!([], cfg)
      [span] = store!([span()], cfg)
      racy = config(repo: DatasetDeletedRepo)

      assert {:error, :not_found} =
               Datasets.copy_span_to_dataset(dataset.id, span.trace_id, span.span_id,
                 config: racy
               )

      assert {:error, :not_found} = Datasets.get_dataset(dataset.id, config: cfg)
    end

    # TC-1.13.8
    test "missing, out-of-scope and other-scope spans are refused without a write", %{cfg: cfg} do
      d = create!([scope: "t1"], cfg)
      [s1] = store!([span(scope: "t1")], cfg)
      [s2] = store!([span(scope: "t2")], cfg)

      [r, c] =
        store!(trace(spans: 2, scope: nil) |> then(fn [r, c] -> [%{r | scope: "t1"}, c] end), cfg)

      assert r.parent_span_id == nil

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(d.id, "ffff", "ffff", config: cfg)

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(d.id, s1.trace_id, s1.span_id,
                 config: cfg,
                 scopes: ["t9"]
               )

      assert {:error, :scope_mismatch} =
               Datasets.copy_span_to_dataset(d.id, s2.trace_id, s2.span_id,
                 config: cfg,
                 scopes: :all
               )

      assert {:ok, 0} = Datasets.count_examples(d.id, config: cfg)

      assert {:ok, _, :created} =
               Datasets.copy_span_to_dataset(d.id, c.trace_id, c.span_id,
                 config: cfg,
                 scopes: :all
               )

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(d.id, c.trace_id, c.span_id,
                 config: cfg,
                 scopes: ["t9"]
               )

      Repo.query!("DELETE FROM cupel_spans WHERE trace_id = $1 AND span_id = $2", [
        c.trace_id,
        c.span_id
      ])

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(d.id, c.trace_id, c.span_id,
                 config: cfg,
                 scopes: :all
               )

      assert {:ok, 1} = Datasets.count_examples(d.id, config: cfg)

      # An untagged trace copies into a nil-scope dataset.
      n = create!([scope: nil], cfg)
      [u_root | _] = store!(trace(spans: 2, scope: nil), cfg)

      assert {:ok, _, :created} =
               Datasets.copy_span_to_dataset(n.id, u_root.trace_id, u_root.span_id,
                 config: cfg,
                 scopes: :all
               )

      # ...but not into a scoped one, and a scoped span not into the nil-scope dataset.
      assert {:error, :scope_mismatch} =
               Datasets.copy_span_to_dataset(d.id, u_root.trace_id, u_root.span_id, config: cfg)

      assert {:error, :scope_mismatch} =
               Datasets.copy_span_to_dataset(n.id, s1.trace_id, s1.span_id, config: cfg)
    end

    test "a span already copied but now in another scope view is refused, not :existing",
         %{cfg: cfg} do
      d = create!([scope: "t1"], cfg)
      [s1] = store!([span(scope: "t1")], cfg)

      assert {:ok, _, :created} =
               Datasets.copy_span_to_dataset(d.id, s1.trace_id, s1.span_id, config: cfg)

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_dataset(d.id, s1.trace_id, s1.span_id,
                 config: cfg,
                 scopes: ["t2"]
               )
    end

    test "a dataset that does not exist or is outside the scopes is :not_found", %{cfg: cfg} do
      d = create!([scope: "t1"], cfg)
      [s1] = store!([span(scope: "t1")], cfg)

      assert {:error, :not_found} =
               Datasets.copy_span_to_dataset(999_999_999, s1.trace_id, s1.span_id, config: cfg)

      # A viewer who sees the span (scope t1 via a second grant) but not the dataset.
      other = create!([scope: "t3"], cfg)

      assert {:error, :not_found} =
               Datasets.copy_span_to_dataset(other.id, s1.trace_id, s1.span_id,
                 config: cfg,
                 scopes: ["t1"]
               )

      assert {:ok, 0} = Datasets.count_examples(d.id, config: cfg)
    end
  end

  # TC-1.13.9
  describe "database failures" do
    test "every function tags a lost database as :unavailable, never raising" do
      down = config(repo: Cupel.Test.FailingRepo)
      dataset = %Dataset{id: 1, scope: nil}

      assert {:error, :unavailable} = Datasets.create_dataset(%{name: "d"}, config: down)

      assert {:error, :unavailable} =
               Datasets.add_example(dataset, %{input: %{}, expected: %{}, metadata: %{}},
                 config: down
               )

      assert {:error, :unavailable} = Datasets.copy_span_to_dataset(1, "t", "s", config: down)
      assert {:error, :unavailable} = Datasets.delete_example(1, config: down)
      assert {:error, :unavailable} = Datasets.list_datasets(config: down)
      assert {:error, :unavailable} = Datasets.count_datasets(config: down)
      assert {:error, :unavailable} = Datasets.get_dataset(1, config: down)
      assert {:error, :unavailable} = Datasets.get_dataset_by_name(nil, "d", config: down)
      assert {:error, :unavailable} = Datasets.list_examples(1, config: down)
      assert {:error, :unavailable} = Datasets.count_examples(1, config: down)

      # add_example's scope check under a scopes list reads first, and that read fails too.
      assert {:error, :unavailable} =
               Datasets.add_example(%Dataset{id: 1, scope: "t1"}, example(),
                 config: down,
                 scopes: ["t1"]
               )
    end

    test "every function tags a slow database as :timeout, never raising" do
      slow = config(repo: Cupel.Test.TimeoutRepo)
      dataset = %Dataset{id: 1, scope: nil}

      assert {:error, :timeout} = Datasets.create_dataset(%{name: "d"}, config: slow)
      assert {:error, :timeout} = Datasets.copy_span_to_dataset(1, "t", "s", config: slow)
      assert {:error, :timeout} = Datasets.add_example(dataset, example(), config: slow)
      assert {:error, :timeout} = Datasets.delete_example(1, config: slow)
      assert {:error, :timeout} = Datasets.list_datasets(config: slow)
      assert {:error, :timeout} = Datasets.count_datasets(config: slow)
      assert {:error, :timeout} = Datasets.get_dataset(1, config: slow)
      assert {:error, :timeout} = Datasets.get_dataset_by_name("t", "d", config: slow)
      assert {:error, :timeout} = Datasets.list_examples(1, config: slow)
      assert {:error, :timeout} = Datasets.count_examples(1, config: slow)
    end

    test "the sandbox's checkout-timeout shape is :timeout too" do
      down = config(repo: Cupel.Test.FailingRepo)

      assert {:error, :timeout} =
               Datasets.list_datasets(config: down, raise: RepoErrors.checkout_timeout())
    end

    test "with no :config and no instance started as Cupel, every call is :not_started" do
      dataset = %Dataset{id: 1, scope: nil}
      assert {:error, :not_started} = Datasets.create_dataset(%{name: "d"}, [])
      assert {:error, :not_started} = Datasets.add_example(dataset, example(), [])
      assert {:error, :not_started} = Datasets.copy_span_to_dataset(1, "t", "s", [])
      assert {:error, :not_started} = Datasets.delete_example(1, [])
      assert {:error, :not_started} = Datasets.list_datasets([])
      assert {:error, :not_started} = Datasets.count_datasets([])
      assert {:error, :not_started} = Datasets.get_dataset(1, [])
      assert {:error, :not_started} = Datasets.get_dataset_by_name(nil, "d", [])
      assert {:error, :not_started} = Datasets.list_examples(1, [])
      assert {:error, :not_started} = Datasets.count_examples(1, [])
    end
  end

  test "writes go into the configured prefix", %{cfg: _} do
    prefix = "sl_ds_#{System.unique_integer([:positive])}"
    Repo.query!(~s(CREATE SCHEMA "#{prefix}"))

    Repo.query!(
      ~s[CREATE TABLE "#{prefix}".cupel_datasets (LIKE public.cupel_datasets INCLUDING ALL)]
    )

    cfg = config(prefix: prefix)

    assert {:ok, %Dataset{}} = Datasets.create_dataset(%{name: "p"}, config: cfg)
    assert %{rows: [[1]]} = Repo.query!(~s[SELECT count(*)::int FROM "#{prefix}".cupel_datasets])

    assert %{rows: [[0]]} =
             Repo.query!("SELECT count(*)::int FROM public.cupel_datasets WHERE name = 'p'")
  end

  # G16: create-or-find a dataset by name and copy the span into it, in one transaction.
  describe "copy_span_to_named_dataset/5" do
    # Cupel.Test.Repo, but the first read of a dataset finds nothing: another caller creates
    # the same name between this caller's read and its insert.
    defmodule RacedNameRepo do
      @moduledoc false
      alias Cupel.Test.Repo

      @spec one(term(), keyword()) :: term()
      def one(%Ecto.Query{from: %{source: {_, Cupel.Dataset}}} = query, opts) do
        if Process.get(:raced_name_read),
          do: Repo.one(query, opts),
          else: Process.put(:raced_name_read, true) && nil
      end

      def one(query, opts), do: Repo.one(query, opts)
      @spec all(term(), keyword()) :: term()
      def all(query, opts), do: Repo.all(query, opts)
      @spec insert(term(), keyword()) :: term()
      def insert(changeset, opts), do: Repo.insert(changeset, opts)
      @spec insert_all(term(), list(), keyword()) :: term()
      def insert_all(schema, rows, opts), do: Repo.insert_all(schema, rows, opts)
      @spec transaction(term(), keyword()) :: term()
      def transaction(fun, opts), do: Repo.transaction(fun, opts)
      @spec rollback(term()) :: no_return()
      def rollback(value), do: Repo.rollback(value)
    end

    test "creates the dataset, then finds it by name; nil is one scope", %{cfg: cfg} do
      [span] = store!([span(scope: "t1")], cfg)
      [plain] = store!([span(scope: nil)], cfg)

      assert {:ok, %Dataset{id: id, scope: "t1"}, %Example{id: ex}, :created} =
               Datasets.copy_span_to_named_dataset("t1", "n", span.trace_id, span.span_id,
                 config: cfg
               )

      assert {:ok, %Dataset{id: ^id}, %Example{id: ^ex}, :existing} =
               Datasets.copy_span_to_named_dataset("t1", "n", span.trace_id, span.span_id,
                 config: cfg
               )

      for outcome <- [:created, :existing] do
        assert {:ok, %Dataset{scope: nil}, _, ^outcome} =
                 Datasets.copy_span_to_named_dataset(nil, "n", plain.trace_id, plain.span_id,
                   config: cfg
                 )
      end

      assert {:ok, 2} = Datasets.count_datasets(config: cfg)
    end

    test "a name a racing caller created first is that dataset", %{cfg: cfg} do
      [span] = store!([span(scope: "t1")], cfg)
      raced = create!([scope: "t1", name: "raced"], cfg)

      assert {:ok, %Dataset{id: id}, _, :created} =
               Datasets.copy_span_to_named_dataset("t1", "raced", span.trace_id, span.span_id,
                 config: config(repo: RacedNameRepo)
               )

      assert id == raced.id
      assert Process.get(:raced_name_read)
      assert {:ok, 1} = Datasets.count_datasets(config: cfg)
    end

    test "a failed copy rolls back the new dataset; a bad name or scope writes nothing",
         %{cfg: cfg} do
      [span] = store!([span(scope: "t1")], cfg)

      assert {:error, :scope_mismatch} =
               Datasets.copy_span_to_named_dataset("t2", "n", span.trace_id, span.span_id,
                 config: cfg
               )

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_named_dataset("t1", "n", span.trace_id, "nope", config: cfg)

      assert {:error, :span_not_found} =
               Datasets.copy_span_to_named_dataset("t1", "n", span.trace_id, nil, config: cfg)

      assert {:error, %Ecto.Changeset{}} =
               Datasets.copy_span_to_named_dataset("t1", "", span.trace_id, span.span_id,
                 config: cfg
               )

      assert {:error, %Ecto.Changeset{} = changeset} =
               Datasets.copy_span_to_named_dataset("t1", "n", span.trace_id, span.span_id,
                 config: cfg,
                 scopes: ["t2"]
               )

      assert changeset.errors[:scope]
      assert {:ok, 0} = Datasets.count_datasets(config: cfg)

      down = config(repo: Cupel.Test.FailingRepo)

      assert {:error, :unavailable} =
               Datasets.copy_span_to_named_dataset("t1", "n", "t", "s", config: down)
    end
  end

  describe "Cupel.Example.unwrap/1" do
    test "returns the wrapped value, or the map itself" do
      assert Example.unwrap(%{"value" => [1, 2]}) == [1, 2]
      assert Example.unwrap(%{"value" => nil}) == nil
      assert Example.unwrap(%{"q" => "a"}) == %{"q" => "a"}
      assert Example.unwrap(%{"value" => 1, "other" => 2}) == %{"value" => 1, "other" => 2}
    end
  end
end
