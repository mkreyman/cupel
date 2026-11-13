defmodule Cupel.Cost do
  @moduledoc false

  # Cost of an LLM span from the host's price table (USD per 1M tokens, configured as
  # :prices). Cupel ships no prices. An unpriced model gets a nil cost, never a zero that
  # reads as free, and a warning logged once per model by the writer that saw it.

  require Logger

  @million Decimal.new(1_000_000)

  @type price :: %{input: Decimal.t(), output: Decimal.t()}
  @type prices :: %{optional(String.t()) => price()}

  @doc """
  `(input_tokens * price.input + output_tokens * price.output) / 1_000_000` as an exact
  Decimal for the span's model (exact, case-sensitive), a nil count counting as 0; nil
  when the span has no model, the model has no price, or both counts are nil.
  """
  @spec compute(map(), prices()) :: Decimal.t() | nil
  def compute(%{model: model} = span, prices) when is_binary(model) and is_map(prices) do
    input = Map.get(span, :input_tokens)
    output = Map.get(span, :output_tokens)

    with %{input: in_price, output: out_price} <- Map.get(prices, model),
         true <- count?(input) and count?(output),
         false <- is_nil(input) and is_nil(output) do
      in_price
      |> Decimal.mult(input || 0)
      |> Decimal.add(Decimal.mult(out_price, output || 0))
      |> Decimal.div(@million)
    else
      _ -> nil
    end
  end

  def compute(_span, _prices), do: nil

  @doc """
  Sets `:cost` to `compute/2` when the span's cost is nil and returns `{span, warned}`; a
  cost the caller set is kept. Logs `No price for model <model>: cost is blank.` once per
  model not in `warned` (a span with a model, a token count and no price) and returns
  `warned` with it added.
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
    tokens? = Map.get(span, :input_tokens) != nil or Map.get(span, :output_tokens) != nil

    if tokens? and not Map.has_key?(prices, model) and not MapSet.member?(warned, model) do
      Logger.warning("No price for model #{model}: cost is blank.")
      MapSet.put(warned, model)
    else
      warned
    end
  end

  defp maybe_warn(_span, _cost, _prices, warned), do: warned

  defp count?(nil), do: true
  defp count?(n), do: is_integer(n) and n >= 0
end
