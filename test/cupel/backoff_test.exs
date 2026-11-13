defmodule Cupel.BackoffTest do
  use ExUnit.Case, async: true

  alias Cupel.Backoff

  defp cap(n), do: min(30_000, 1_000 * Integer.pow(2, min(n - 1, 30)))

  # TC-1.5.9
  test "every delay stays inside its jitter range" do
    for n <- Enum.to_list(1..10) ++ [100_000], _ <- 1..1_000 do
      delay = Backoff.delay(n, min: 1_000, max: 30_000)
      assert delay in div(cap(n), 2)..cap(n)
    end
  end

  # TC-1.5.9
  test "the lowest and highest rand give half the cap and the cap" do
    for n <- [1, 2, 3, 5, 6, 7, 100_000] do
      assert Backoff.delay(n, min: 1_000, max: 30_000, rand: fn _ -> 1 end) == div(cap(n), 2)
      assert Backoff.delay(n, min: 1_000, max: 30_000, rand: fn k -> k end) == cap(n)
    end
  end

  test "the top of the range doubles from min to max" do
    top = for n <- 1..7, do: Backoff.delay(n, min: 1_000, max: 30_000, rand: & &1)
    assert top == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
  end

  test "a min of 1 stays in 0..1 and min above max is capped at max" do
    assert Backoff.delay(1, min: 1, max: 10, rand: fn _ -> 1 end) == 0
    assert Backoff.delay(1, min: 1, max: 10, rand: & &1) == 1
    assert Backoff.delay(1, min: 50, max: 10, rand: & &1) == 10
  end

  test "n below 1 is treated as the first attempt" do
    assert Backoff.delay(0, min: 1_000, max: 30_000, rand: & &1) == 1_000
  end
end
