defmodule Cupel.Cost do
  @moduledoc false

  # Cost of an LLM span from the host's price table (USD per 1M tokens, configured as
  # :prices). Cupel ships no prices. An unpriced model gets a nil cost, never a zero that
  # reads as free, and a warning logged once per model by the writer that saw it.

  require Logger

  @million Decimal.new(1_000_000)

  # Distinct unpriced models a writer remembers (and warns about); past it, a new one is
  # neither warned about nor kept, so model strings an end user chooses cannot grow the
  # writer's state or flood the log.
  @max_warned 1_000

  @type price :: %{
          required(:input) => Decimal.t(),
          required(:output) => Decimal.t(),
          optional(:cache_read) => Decimal.t(),
          optional(:cache_write) => Decimal.t()
        }
  @type prices :: %{optional(String.t()) => price()}

  # Each token count and the key of its price.
  @counts [
    input_tokens: :input,
    output_tokens: :output,
    cache_read_tokens: :cache_read,
    cache_write_tokens: :cache_write
  ]

  @doc """
  The sum of each token count times its price (`input_tokens` at `:input`, `output_tokens`
  at `:output`, `cache_read_tokens` at `:cache_read`, `cache_write_tokens` at
  `:cache_write`) over 1,000,000, as an exact Decimal for the span's model (exact,
  case-sensitive), a nil count counting as 0; nil when the span has no model, the model has
  no price, every count is nil, or a count above 0 has no price (a cost that leaves cached
  tokens out would read as the whole cost).
  """
  @spec compute(map(), prices()) :: Decimal.t() | nil
  def compute(%{model: model} = span, prices) when is_binary(model) and is_map(prices) do
    counts = for {field, key} <- @counts, count = Map.get(span, field), do: {key, count}

    with %{} = price <- Map.get(prices, model),
         true <- counts != [] and Enum.all?(counts, fn {_key, count} -> count?(count) end),
         true <- unpriced(counts, price) == [] do
      counts
      |> Enum.reject(fn {_key, count} -> count == 0 end)
      |> Enum.reduce(Decimal.new(0), fn {key, count}, sum ->
        Decimal.add(sum, Decimal.mult(Map.fetch!(price, key), count))
      end)
      |> Decimal.div(@million)
    else
      _ -> nil
    end
  end

  def compute(_span, _prices), do: nil

  @doc """
  Sets `:cost` to `compute/2` when the span's cost is nil and returns `{span, warned}`; a
  cost the caller set is kept. Logs `No price for model "<model>": cost is blank.` (the
  model inspected) once per model not in `warned` (a span with a model, a token count and
  no price), or `No cache price for model "<model>": cost is blank.` when only the price of
  its cached tokens is missing, and returns `warned` with the model added, until `warned`
  holds 1,000 models; after that it logs and adds nothing.
  """
  @spec apply(term(), prices(), MapSet.t(String.t())) :: {term(), MapSet.t(String.t())}
  def apply(%{} = span, prices, warned) do
    case Map.get(span, :cost) do
      nil ->
        cost = compute(span, prices)
        {Map.put(span, :cost, cost), maybe_warn(span, cost, prices, warned)}

      _given ->
        {span, warned}
    end
  end

  def apply(span, _prices, warned), do: {span, warned}

  defp maybe_warn(%{model: model} = span, nil, prices, warned) when is_binary(model) do
    missing = missing_price(span, Map.get(prices, model))

    if missing != nil and not MapSet.member?(warned, model) and
         MapSet.size(warned) < @max_warned do
      # The model string is the caller's (an end user may choose it): quoted, so a newline
      # or an escape code cannot forge a log line.
      Logger.warning("No #{missing} for model #{inspect(model)}: cost is blank.")
      MapSet.put(warned, model)
    else
      warned
    end
  end

  defp maybe_warn(_span, _cost, _prices, warned), do: warned

  # What the host's price table lacks for this span, or nil when the cost is blank for
  # another reason (no token count, a malformed one).
  defp missing_price(span, price) do
    counts = for {field, key} <- @counts, count = Map.get(span, field), do: {key, count}

    cond do
      counts == [] -> nil
      price == nil -> "price"
      unpriced(counts, price) != [] -> "cache price"
      true -> nil
    end
  end

  # Only the cache prices are optional (Cupel.Config).
  defp unpriced(counts, price),
    do: for({key, count} <- counts, count != 0, not Map.has_key?(price, key), do: key)

  defp count?(n), do: is_integer(n) and n >= 0
end
