defmodule Cupel.IngestBoundsTest.Calendar do
  @moduledoc false
  # Only the module identity matters: to_row refuses a DateTime of any calendar but ISO.
end

defmodule Cupel.IngestBoundsTest.PoisonRepo do
  @moduledoc false
  # Cupel.Test.Repo, except that a chunk holding a row named "poison" is refused with
  # opts[:poison_code] (a SQLSTATE, or :encode for an encoder failure), and a lone row named
  # "down" fails as a lost connection.

  alias Cupel.Test.Repo
  alias Cupel.Test.RepoErrors

  @spec insert_all(module(), [map()], keyword()) :: {non_neg_integer(), nil}
  def insert_all(schema, rows, opts) do
    {code, opts} = Keyword.pop(opts, :poison_code)
    {notify, opts} = Keyword.pop(opts, :notify)
    if notify, do: send(notify, {:insert_all, length(rows)})

    cond do
      Enum.any?(rows, &(&1.name == "poison")) -> raise refusal(code)
      Enum.any?(rows, &(&1.name == "down")) -> raise RepoErrors.unavailable()
      true -> Repo.insert_all(schema, rows, opts)
    end
  end

  defp refusal(:encode), do: DBConnection.EncodeError.exception("cannot encode")

  defp refusal(code),
    do: %Postgrex.Error{postgres: %{code: :data_error, pg_code: code, message: "refused"}}
end

defmodule Cupel.IngestBoundsTest do
  # Hardening #11 item 8: a span the database will never accept must not stall the writer.
  # (a) Span.to_row/1 refuses every value Postgres or the encoder would refuse; (b) a chunk
  # the database still refuses with a data error is written row by row, the failing rows
  # counted invalid.
  use Cupel.DataCase, async: true

  alias Cupel.Span
  alias Cupel.Store
  alias Cupel.Test.RepoErrors

  defp nested(depth), do: Enum.reduce(1..depth, "x", fn _, acc -> [acc] end)

  defp nested_map(depth), do: Enum.reduce(1..depth, "x", fn _, acc -> %{"k" => acc} end)

  describe "to_row/1 refuses what the database or the encoder would refuse" do
    test "an improper list, at any depth, without raising" do
      assert Span.json?(["a" | "b"]) == false
      assert Span.json?(%{"k" => [1, 2 | 3]}) == false
      assert Span.to_row(span(%{input: ["a" | "b"]})) == {:error, {:invalid, :input}}

      assert Span.to_row(span(%{attributes: %{"a" => [1 | 2]}})) ==
               {:error, {:invalid, :attributes}}
    end

    test "nesting past 64 levels of lists or maps" do
      assert Span.json?(nested(64))
      assert Span.json?(nested_map(64))
      refute Span.json?(nested(65))
      refute Span.json?(nested_map(65))
      refute Span.json?(%{"a" => [nested_map(64)]})
      assert Span.to_row(span(%{output: nested(25_000)})) == {:error, {:invalid, :output}}
    end

    test "a Decimal the encoder cannot write" do
      refute Span.json?(Decimal.new(1, 1, 7_000))
      refute Span.json?(Decimal.new(1, 1, -7_000))
      refute Span.json?(%{"n" => Decimal.new(1, 10 ** 1_200, 0)})
      assert Span.json?(Decimal.new("123.456"))
      assert Span.json?(Decimal.new(1, 1, 100))
    end

    test "a cost whose scale Postgres cannot take is rounded to the column's 10 places" do
      assert {:ok, %{cost: cost}} = Span.to_row(span(%{cost: Decimal.new(1, 1, -20_000)}))
      assert Decimal.equal?(cost, 0)
      assert {:ok, %{cost: cost}} = Span.to_row(span(%{cost: Decimal.new("0.12345678901")}))
      assert Decimal.equal?(cost, Decimal.new("0.1234567890"))
    end

    test "a started_at outside years 1 to 9999 or in another calendar" do
      for year <- [0, -5_000, 10_000] do
        dt = %{DateTime.utc_now() | year: year, month: 1, day: 1}
        assert Span.to_row(span(%{started_at: dt})) == {:error, {:invalid, :started_at}}
      end

      assert {:ok, _} = Span.to_row(span(%{started_at: ~U[0001-01-01 00:00:00Z]}))
      assert {:ok, _} = Span.to_row(span(%{started_at: ~U[9999-12-31 23:59:59.999999Z]}))

      other = %{DateTime.utc_now() | calendar: Cupel.IngestBoundsTest.Calendar}
      assert Span.to_row(span(%{started_at: other})) == {:error, {:invalid, :started_at}}
    end

    test "an id, a scope, a name, a model or a provider past its length" do
      long = fn n -> String.duplicate("a", n) end

      for field <- [:trace_id, :span_id, :parent_span_id] do
        assert {:ok, _} = Span.to_row(span(%{field => long.(128)}))
        assert Span.to_row(span(%{field => long.(129)})) == {:error, {:invalid, field}}
      end

      assert {:ok, _} = Span.to_row(span(%{scope: long.(1_024)}))
      assert Span.to_row(span(%{scope: long.(1_025)})) == {:error, {:invalid, :scope}}

      for field <- [:name, :model, :provider] do
        assert {:ok, _} = Span.to_row(span(%{field => long.(2_048)}))
        assert Span.to_row(span(%{field => long.(2_049)})) == {:error, {:invalid, field}}
      end
    end
  end

  describe "insert_all/2 against Postgres" do
    test "a span with any of the triggers is counted invalid and the rest are stored" do
      cfg = config([])

      poison = [
        # Random, so Postgres cannot compress it under the index row limit.
        span(%{scope: Base.encode16(:crypto.strong_rand_bytes(1_500))}),
        span(%{input: nested(25_000)}),
        span(%{input: ["a" | "b"]}),
        span(%{output: Decimal.new(1, 1, 7_000)}),
        span(%{started_at: %{DateTime.utc_now() | year: -5_000}}),
        span(%{cost: Decimal.new(1, 1, -20_000)})
      ]

      good = span(%{})

      assert Store.insert_all(poison ++ [good], config: cfg) ==
               {:ok, %{inserted: 2, invalid: 5}}

      assert Repo.aggregate(Span, :count) == 2
    end
  end

  describe "insert_all/2 when the database refuses a chunk" do
    test "a data error (class 22, 23 or 54) is retried row by row, refused rows invalid" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)

      for code <- ["22003", "23514", "54000", "54001"] do
        spans = [span(%{name: "ok-1"}), span(%{name: "poison"}), span(%{name: "ok-2"})]

        assert Store.insert_all(spans, config: cfg, poison_code: code) ==
                 {:ok, %{inserted: 2, invalid: 1}}
      end

      assert Repo.aggregate(Span, :count) == 8
    end

    # Hardening #12 review 3: a refused chunk is bisected, so one bad row among n costs
    # O(log n) round trips, not n, and fits the writer's insert deadline.
    test "one refused row among 1,000 costs about 2 log2(n) round trips, not n" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)
      good = for i <- 1..999, do: span(%{name: "ok-#{i}"})
      spans = List.insert_at(good, 500, span(%{name: "poison"}))

      assert Store.insert_all(spans, config: cfg, poison_code: "22003", notify: self()) ==
               {:ok, %{inserted: 999, invalid: 1}}

      calls = round_trips(0)
      assert calls <= 2 * 10 + 1, "#{calls} round trips"
      assert Repo.aggregate(Span, :count) == 999
    end

    # Lean review of #12: when both halves are refused, the rest goes row by row, so a
    # refusal in every row costs about n + 3 round trips, not the 2n of bisecting to the end.
    test "every row of 100 refused costs about n round trips, not 2n" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)
      spans = for _ <- 1..100, do: span(%{name: "poison"})

      assert Store.insert_all(spans, config: cfg, poison_code: "23514", notify: self()) ==
               {:ok, %{inserted: 0, invalid: 100}}

      calls = round_trips(0)
      assert calls <= 100 + 3, "#{calls} round trips"
    end

    test "every row refused is counted invalid, each alone" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)
      spans = for _ <- 1..5, do: span(%{name: "poison"})

      assert Store.insert_all(spans, config: cfg, poison_code: "23514") ==
               {:ok, %{inserted: 0, invalid: 5}}
    end

    test "an encode error is retried row by row" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)
      spans = [span(%{name: "poison"}), span(%{name: "ok"})]

      assert Store.insert_all(spans, config: cfg, poison_code: :encode) ==
               {:ok, %{inserted: 1, invalid: 1}}
    end

    test "a connection error is not a data error and fails the batch" do
      cfg = config(repo: Cupel.Test.FailingRepo)

      assert Store.insert_all([span(%{})], config: cfg, raise: RepoErrors.unavailable()) ==
               {:error, :unavailable}

      other = %Postgrex.Error{postgres: %{code: :undefined_table, pg_code: "42P01"}}
      assert Store.insert_all([span(%{})], config: cfg, raise: other) == {:error, :unavailable}
    end

    test "a connection error during the row by row pass fails the batch" do
      cfg = config(repo: Cupel.IngestBoundsTest.PoisonRepo)
      spans = [span(%{name: "poison"}), span(%{name: "down"})]

      assert Store.insert_all(spans, config: cfg, poison_code: "22003") ==
               {:error, :unavailable}
    end
  end

  defp round_trips(acc) do
    receive do
      {:insert_all, _rows} -> round_trips(acc + 1)
    after
      0 -> acc
    end
  end
end
