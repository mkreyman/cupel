defmodule Cupel.Backoff do
  @moduledoc false

  # Every retry in Cupel (the writer's database retries, the Guardian's restart delay) waits
  # Backoff.delay/2: exponential with "equal jitter", so nodes that failed together never
  # retry in lock step. Pure: the random source is injected.

  @type opts :: [
          min: pos_integer(),
          max: pos_integer(),
          rand: (pos_integer() -> pos_integer())
        ]

  @doc """
  The delay in ms before the `n`th consecutive retry (`n` from 1): with
  `cap = min(max, min * 2^(n - 1))` (the exponent clamped at 30, so a long outage never
  grows it), an integer in `div(cap, 2)..cap`, drawn with `opts[:rand]` (default
  `&:rand.uniform/1`, which returns 1..k). Options `:min` and `:max` are required.
  """
  @spec delay(integer(), opts()) :: non_neg_integer()
  def delay(n, opts) do
    min = Keyword.fetch!(opts, :min)
    max = Keyword.fetch!(opts, :max)
    rand = Keyword.get(opts, :rand, &:rand.uniform/1)

    exponent = n |> max(1) |> Kernel.-(1) |> min(30)
    cap = min(max, min * Integer.pow(2, exponent))
    half = div(cap, 2)

    half + rand.(cap - half + 1) - 1
  end
end
