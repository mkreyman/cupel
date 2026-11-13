defmodule Cupel.Web.FormatTest do
  use ExUnit.Case, async: true

  alias Cupel.Web.Format

  # TC-1.11.2 (AC-1.11.1)
  test "durations: ms with one decimal below 1 s, else s with two" do
    assert Format.duration(950) == "1.0 ms"
    assert Format.duration(1_234_000) == "1.23 s"
    assert Format.duration(0) == "0.0 ms"
    assert Format.duration(12_345) == "12.3 ms"
    assert Format.duration(999_949) == "999.9 ms"
    assert Format.duration(999_950) == "1.00 s"
    assert Format.duration(61_005_000) == "61.01 s"
    assert Format.duration(nil) == ""
  end

  # TC-1.11.2 (AC-1.11.1)
  test "cost: USD with 4 decimals below $1, else 2, blank when nil" do
    assert Format.cost(Decimal.new("0.01234")) == "$0.0123"
    assert Format.cost(Decimal.new("12.5")) == "$12.50"
    assert Format.cost(Decimal.new("1")) == "$1.00"
    assert Format.cost(Decimal.new("0")) == "$0.0000"
    assert Format.cost(nil) == ""
  end

  # G29 (AC-1.11.1): the places are chosen by the rounded value, so a cost that rounds up
  # to a dollar shows as dollars and cents, never "$1.0000".
  test "cost: a value that rounds to $1 or more gets 2 decimals" do
    assert Format.cost(Decimal.new("0.99995")) == "$1.00"
    assert Format.cost(Decimal.new("0.99999")) == "$1.00"
    assert Format.cost(Decimal.new("-0.99996")) == "$-1.00"
    assert Format.cost(Decimal.new("0.99994")) == "$0.9999"
  end

  # TC-1.11.2 (AC-1.11.1)
  test "tokens with thousands separators, and the timestamp in UTC" do
    assert Format.tokens(1_234_567) == "1,234,567"
    assert Format.tokens(999) == "999"
    assert Format.tokens(1000) == "1,000"
    assert Format.tokens(0) == "0"
    assert Format.tokens(nil) == ""
    assert Format.timestamp(~U[2026-11-12 14:03:07.123Z]) == "2026-11-12 14:03:07 UTC"
    assert Format.timestamp(nil) == ""
    assert Format.status(:error) == "Error"
    assert Format.status(false) == "OK"
  end

  # Review #6 finding 8: one encoding for every link to a trace.
  test "trace_path percent-encodes the id as one path segment" do
    assert Format.trace_path("/cupel", "abc123") == "/cupel/traces/abc123"
    assert Format.trace_path("/cupel/", "order/42") == "/cupel/traces/order%2F42"
    assert Format.trace_path("/cupel", "run?1#a") == "/cupel/traces/run%3F1%23a"
    assert Format.trace_path("/", "a b") == "/traces/a%20b"
  end
end
