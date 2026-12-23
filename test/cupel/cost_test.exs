defmodule Cupel.CostTest do
  use ExUnit.Case, async: true

  import Cupel.Test.LogCapture

  alias Cupel.Config
  alias Cupel.Cost

  @prices %{"claude-x" => %{input: Decimal.new("3.00"), output: Decimal.new("15.00")}}

  # TC-1.8.1
  test "compute/2 multiplies exactly per 1M tokens" do
    result =
      Cost.compute(%{model: "claude-x", input_tokens: 1234, output_tokens: 567}, @prices)

    assert Decimal.equal?(result, Decimal.new("0.012207"))

    result2 = Cost.compute(%{model: "claude-x", input_tokens: 1000, output_tokens: nil}, @prices)
    assert Decimal.equal?(result2, Decimal.new("0.003"))

    one_token =
      Cost.compute(%{model: "m", input_tokens: 1}, %{
        "m" => %{input: Decimal.new("0.01"), output: Decimal.new(0)}
      })

    assert Decimal.equal?(one_token, Decimal.new("1.0E-8"))
  end

  # TC-1.8.2
  test "compute/2 returns nil for no model, an unknown or differently-cased model, and no tokens" do
    assert Cost.compute(%{model: nil, input_tokens: 5, output_tokens: 5}, @prices) == nil
    assert Cost.compute(%{model: "Claude-X", input_tokens: 5, output_tokens: 5}, @prices) == nil

    assert Cost.compute(%{model: "claude-x", input_tokens: nil, output_tokens: nil}, @prices) ==
             nil

    assert Cost.compute(%{model: "claude-x"}, @prices) == nil
  end

  test "compute/2 returns nil rather than raising on a malformed span" do
    assert Cost.compute(%{model: "claude-x", input_tokens: "5"}, @prices) == nil
    assert Cost.compute(%{model: "claude-x", input_tokens: -5}, @prices) == nil
    assert Cost.compute(:not_a_span, @prices) == nil
  end

  # TC-1.8.3
  test "Config normalizes prices to Decimal and defaults to an empty map" do
    assert Config.validate!(repo: Cupel.Test.Repo).prices == %{}

    price =
      Config.validate!(repo: Cupel.Test.Repo, prices: %{"m" => %{input: 3, output: "15.5"}}).prices[
        "m"
      ]

    assert price == %{input: Decimal.new(3), output: Decimal.new("15.5")}

    kept =
      Config.validate!(
        repo: Cupel.Test.Repo,
        prices: %{"m" => %{input: Decimal.new("0.25"), output: 0}}
      )

    assert kept.prices["m"] == %{input: Decimal.new("0.25"), output: Decimal.new(0)}
  end

  # TC-1.8.4
  test "Config refuses floats, negatives, junk strings and missing keys with the fixed message" do
    for entry <- [
          %{input: 3.0, output: 1},
          %{input: -1, output: 1},
          %{input: "abc", output: 1},
          %{input: "1.5x", output: 1},
          %{input: "NaN", output: 1},
          %{input: 1, output: Decimal.new("-2")},
          %{input: 1},
          %{input: 1, output: 1, cache_read: 0.1},
          %{input: 1, output: 1, cache_write: nil},
          :not_a_map
        ] do
      message =
        "Cupel :prices for \"m\": input and output (and cache_read and cache_write, when " <>
          "given) must be non-negative Decimals, integers or decimal strings (USD per 1M " <>
          "tokens), got: #{inspect(entry)}"

      assert_raise ArgumentError, message, fn ->
        Config.validate!(repo: Cupel.Test.Repo, prices: %{"m" => entry})
      end
    end
  end

  test "Config refuses prices that are not a map of model strings" do
    assert_raise ArgumentError, ~r/:prices/, fn ->
      Config.validate!(repo: Cupel.Test.Repo, prices: [{"m", %{input: 1, output: 1}}])
    end

    assert_raise ArgumentError, ~r/:prices/, fn ->
      Config.validate!(repo: Cupel.Test.Repo, prices: %{m: %{input: 1, output: 1}})
    end
  end

  # TC-1.8.5
  test "apply/3 fills a nil cost and keeps a caller-supplied cost" do
    {span, warned} =
      Cost.apply(
        %{model: "claude-x", input_tokens: 1000, output_tokens: 0, cost: nil},
        @prices,
        MapSet.new()
      )

    assert Decimal.equal?(span.cost, Decimal.new("0.003"))
    assert warned == MapSet.new()

    given = %{model: "claude-x", input_tokens: 1000, output_tokens: 0, cost: Decimal.new("9")}
    assert Cost.apply(given, @prices, MapSet.new(["x"])) == {given, MapSet.new(["x"])}

    missing_key = %{model: "claude-x", input_tokens: 1000}
    {span3, _} = Cost.apply(missing_key, @prices, MapSet.new())
    assert Decimal.equal?(span3.cost, Decimal.new("0.003"))
  end

  test "apply/3 passes something that is not a span through" do
    assert Cost.apply(:junk, @prices, MapSet.new()) == {:junk, MapSet.new()}
  end

  # #17 item 1: Anthropic reports cached input apart from input_tokens.
  describe "prompt-cache tokens" do
    @cached %{
      "claude-x" => %{
        input: Decimal.new("3.00"),
        output: Decimal.new("15.00"),
        cache_read: Decimal.new("0.30"),
        cache_write: Decimal.new("3.75")
      }
    }

    test "are priced at the cache prices" do
      span = %{
        model: "claude-x",
        input_tokens: 200,
        output_tokens: 100,
        cache_read_tokens: 50_000,
        cache_write_tokens: 2_000
      }

      # 0.0006 + 0.0015 + 0.015 + 0.0075
      assert Decimal.equal?(Cost.compute(span, @cached), Decimal.new("0.0246"))

      only_read = %{model: "claude-x", cache_read_tokens: 1_000}
      assert Decimal.equal?(Cost.compute(only_read, @cached), Decimal.new("0.0003"))
    end

    test "without a cache price blank the cost, and zero of them do not" do
      span = %{model: "claude-x", input_tokens: 200, cache_read_tokens: 50_000}
      assert Cost.compute(span, @prices) == nil

      zero = %{model: "claude-x", input_tokens: 1000, cache_read_tokens: 0, cache_write_tokens: 0}
      assert Decimal.equal?(Cost.compute(zero, @prices), Decimal.new("0.003"))

      assert Cost.compute(%{span | cache_read_tokens: -1}, @cached) == nil
    end

    test "without a cache price are warned about once per model" do
      model = "uncached-#{System.unique_integer([:positive])}"
      prices = %{model => @prices["claude-x"]}
      span = %{model: model, input_tokens: 1, cache_write_tokens: 5, cost: nil}

      log =
        capture_log(fn ->
          assert {%{cost: nil}, warned} = Cost.apply(span, prices, MapSet.new())
          assert {_, ^warned} = Cost.apply(span, prices, warned)
        end)

      assert length(String.split(log, "No cache price for model #{inspect(model)}")) == 2
    end

    test "Config keeps the cache prices given" do
      config =
        Config.validate!(
          repo: Cupel.Test.Repo,
          prices: %{"m" => %{input: 3, output: 15, cache_read: "0.3"}}
        )

      assert config.prices["m"] == %{
               input: Decimal.new(3),
               output: Decimal.new(15),
               cache_read: Decimal.new("0.3")
             }
    end
  end

  # TC-1.8.6
  test "the unpriced-model warning is logged once per model" do
    model = "unpriced-#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        {span, w} = Cost.apply(%{model: model, input_tokens: 1, cost: nil}, %{}, MapSet.new())
        assert span.cost == nil
        assert MapSet.member?(w, model)
        {_, ^w} = Cost.apply(%{model: model, input_tokens: 1, cost: nil}, %{}, w)
      end)

    assert length(String.split(log, "No price for model #{inspect(model)}: cost is blank.")) == 2
  end

  # Hardening #11 item 7: the model string is the caller's, so it is quoted, and the set
  # of warned models is bounded.
  test "the warning quotes the model, so a newline or escape code cannot forge a log line" do
    model = "evil-#{System.unique_integer([:positive])}\n[error] forged\e[31m"
    tag = "pid=#{:erlang.pid_to_list(self())}"

    log =
      capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
        Cost.apply(%{model: model, input_tokens: 1, cost: nil}, %{}, MapSet.new())
      end)

    own = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, tag))
    assert [line] = own
    assert line =~ ~S(\n[error] forged\e[31m")
    refute log =~ "\e[31m"
  end

  test "past 1,000 warned models no model is added or logged" do
    full = MapSet.new(1..1_000, &"m#{&1}")
    model = "late-#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        assert {_, ^full} = Cost.apply(%{model: model, input_tokens: 1, cost: nil}, %{}, full)
      end)

    refute log =~ model

    almost = MapSet.delete(full, "m1")
    assert {_, grown} = Cost.apply(%{model: model, input_tokens: 1, cost: nil}, %{}, almost)
    assert MapSet.size(grown) == 1_000
  end

  test "no warning without tokens or without a model" do
    model = "quiet-#{System.unique_integer([:positive])}"

    # capture_log sees every process's lines, and async writer tests log "No price for
    # model" too, so only lines carrying this process's pid count.
    tag = "pid=#{:erlang.pid_to_list(self())}"

    log =
      capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
        assert {_, warned} = Cost.apply(%{model: model, cost: nil}, %{}, MapSet.new())
        assert warned == MapSet.new()
        assert {_, ^warned} = Cost.apply(%{model: nil, input_tokens: 3, cost: nil}, %{}, warned)
      end)

    own = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, tag))
    refute Enum.any?(own, &(&1 =~ "No price for model"))
  end
end
