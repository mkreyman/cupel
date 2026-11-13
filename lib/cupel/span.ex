defmodule Cupel.Span do
  @moduledoc false

  # One row of cupel_spans. to_row/1 is the only place a span map becomes a row, so the
  # store and the writer agree on what a valid span is. It also rejects every value the
  # database would refuse (a NUL byte, invalid UTF-8, an out-of-range integer, a term
  # jsonb cannot hold), because one such row would fail its whole insert chunk.

  use Ecto.Schema

  @kinds [:llm, :tool, :agent, :chain, :retriever, :embedding, :other]
  @statuses [:ok, :error]

  @int4_max 2_147_483_647
  @int8_max 9_223_372_036_854_775_807
  # numeric(20,10) holds at most 10 digits before the decimal point.
  @cost_limit Decimal.new("10000000000")

  @type t :: %__MODULE__{}

  schema "cupel_spans" do
    field :trace_id, :string
    field :span_id, :string
    field :parent_span_id, :string
    field :scope, :string
    field :kind, Ecto.Enum, values: @kinds
    field :name, :string
    field :model, :string
    field :provider, :string
    field :input, Cupel.Types.JSON
    field :output, Cupel.Types.JSON
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :cost, :decimal
    field :status, Ecto.Enum, values: @statuses
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :duration_us, :integer
    field :attributes, Cupel.Types.JSON, default: %{}
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end

  @doc "The seven OpenInference span kinds."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc """
  Turns a span map into the row `Repo.insert_all(Cupel.Span, rows)` writes: every field
  but `id` and `inserted_at`. Unknown keys are ignored. Returns
  `{:error, {:invalid, field}}` naming the first field that cannot be stored.
  """
  @spec to_row(term()) :: {:ok, map()} | {:error, {:invalid, atom()}}
  def to_row(span) when is_map(span) and not is_struct(span) do
    with {:ok, trace_id} <- required_text(span, :trace_id),
         {:ok, span_id} <- required_text(span, :span_id),
         {:ok, parent_span_id} <- optional_text(span, :parent_span_id),
         {:ok, scope} <- optional_text(span, :scope),
         {:ok, kind} <- member(span, :kind, @kinds),
         {:ok, name} <- required_text(span, :name),
         {:ok, model} <- optional_text(span, :model),
         {:ok, provider} <- optional_text(span, :provider),
         {:ok, input} <- json(span, :input),
         {:ok, output} <- json(span, :output),
         {:ok, input_tokens} <- optional_int(span, :input_tokens, @int4_max),
         {:ok, output_tokens} <- optional_int(span, :output_tokens, @int4_max),
         {:ok, cost} <- cost(span),
         {:ok, status} <- member(span, :status, @statuses),
         {:ok, error} <- optional_text(span, :error),
         {:ok, started_at} <- started_at(span),
         {:ok, duration_us} <- optional_int(span, :duration_us, @int8_max),
         {:ok, attributes} <- attributes(span) do
      {:ok,
       %{
         trace_id: trace_id,
         span_id: span_id,
         parent_span_id: parent_span_id,
         scope: scope,
         kind: kind,
         name: name,
         model: model,
         provider: provider,
         input: input,
         output: output,
         input_tokens: input_tokens,
         output_tokens: output_tokens,
         cost: cost,
         status: status,
         error: error,
         started_at: started_at,
         duration_us: duration_us,
         attributes: attributes
       }}
    end
  end

  def to_row(_), do: {:error, {:invalid, :span}}

  defp required_text(span, field) do
    value = Map.get(span, field)

    if text?(value) and String.trim(value) != "",
      do: {:ok, value},
      else: invalid(field)
  end

  defp optional_text(span, field) do
    case Map.get(span, field) do
      nil -> {:ok, nil}
      value -> if text?(value), do: {:ok, value}, else: invalid(field)
    end
  end

  defp member(span, field, allowed) do
    value = Map.get(span, field)
    if value in allowed, do: {:ok, value}, else: invalid(field)
  end

  defp optional_int(span, field, max) do
    case Map.get(span, field) do
      nil -> {:ok, nil}
      n when is_integer(n) and n >= 0 and n <= max -> {:ok, n}
      _ -> invalid(field)
    end
  end

  defp cost(span) do
    case Map.get(span, :cost) do
      nil ->
        {:ok, nil}

      %Decimal{} = cost ->
        if Decimal.inf?(cost) or Decimal.nan?(cost) or
             Decimal.compare(Decimal.abs(cost), @cost_limit) != :lt,
           do: invalid(:cost),
           else: {:ok, cost}

      _ ->
        invalid(:cost)
    end
  end

  defp started_at(span) do
    with %DateTime{} = dt <- Map.get(span, :started_at),
         {:ok, utc} <- DateTime.shift_zone(dt, "Etc/UTC") do
      {us, _precision} = utc.microsecond
      {:ok, %{utc | microsecond: {us, 6}}}
    else
      _ -> invalid(:started_at)
    end
  end

  defp attributes(span) do
    case Map.get(span, :attributes) do
      nil -> {:ok, %{}}
      %{} = attrs when not is_struct(attrs) -> json(span, :attributes)
      _ -> invalid(:attributes)
    end
  end

  defp json(span, field) do
    value = Map.get(span, field)
    if json?(value), do: {:ok, value}, else: invalid(field)
  end

  @doc """
  True when `value` is a term Postgrex's Jason encoding can write into jsonb. Postgres
  refuses \\u0000 inside a jsonb string, so a NUL byte is refused here as in text columns.
  The one check for jsonb written by `to_row/1` and by `Cupel.Datasets`.
  """
  @spec json?(term()) :: boolean()
  def json?(value) when is_binary(value), do: text?(value)
  def json?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  def json?(value) when is_atom(value), do: value |> Atom.to_string() |> text?()
  def json?(value) when is_list(value), do: Enum.all?(value, &json?/1)

  def json?(%Decimal{} = value), do: not (Decimal.inf?(value) or Decimal.nan?(value))

  def json?(%module{}) when module in [DateTime, NaiveDateTime, Date, Time], do: true

  def json?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {k, v} -> json_key?(k) and json?(v) end)

  def json?(_), do: false

  defp json_key?(key) when is_binary(key), do: text?(key)
  defp json_key?(key) when is_atom(key), do: key |> Atom.to_string() |> text?()
  defp json_key?(key) when is_integer(key), do: true
  defp json_key?(_), do: false

  @doc """
  True when `value` is a string Postgres accepts as text: valid UTF-8 with no NUL byte.
  The one predicate for text written by `to_row/1` and for caller text a read binds as a
  query parameter (`Cupel.Store`).
  """
  @spec text?(term()) :: boolean()
  def text?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)

  defp invalid(field), do: {:error, {:invalid, field}}
end
