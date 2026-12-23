defmodule Cupel.Span do
  @moduledoc false

  # One row of cupel_spans. to_row/1 is the only place a span map becomes a row, so the
  # store and the writer agree on what a valid span is. It also rejects every value the
  # database or the encoder would refuse (a NUL byte, invalid UTF-8, an out-of-range
  # integer, a term jsonb cannot hold, JSON nested deeper than @max_depth, a Decimal Jason
  # cannot print, a started_at outside years 1 to 9999, an id or scope too long for the
  # indexes), because one such row would fail its whole insert chunk (hardening #11 item 8).
  # A row the database still refuses is written alone by Cupel.Store.insert_all/2.

  use Ecto.Schema

  @kinds [:llm, :tool, :agent, :chain, :retriever, :embedding, :other]
  @statuses [:ok, :error]

  @int4_max 2_147_483_647
  @int8_max 9_223_372_036_854_775_807
  # numeric(20,10) holds at most 10 digits before the decimal point.
  @cost_limit Decimal.new("10000000000")
  @cost_places 10

  # Bytes. Ids: Cupel's and OpenTelemetry's are 32 or 16 hex characters. Scope: under the
  # ~2.7 KB btree row limit of the (scope, started_at) index, and refused rather than cut,
  # so two long scopes never merge into one tenant. name, model and provider are cut to
  # 1 KB by Cupel.Redactor.Pipeline.bound/2 before they get here; this is the backstop.
  @max_id_bytes 128
  @max_scope_bytes 1_024
  @max_label_bytes 2_048

  # Lists and maps nested deeper than this are refused: Postgres refuses deep jsonb with
  # "stack depth limit exceeded", and the dashboard pretty-prints what is stored.
  @max_depth 64
  # A Decimal is written by Jason as Decimal.to_string(:normal); past this many digits that
  # raises (the library's own limit is 6,178).
  @max_decimal_digits 1_000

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
    field :cache_read_tokens, :integer
    field :cache_write_tokens, :integer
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
    with {:ok, trace_id} <- required_text(span, :trace_id, @max_id_bytes),
         {:ok, span_id} <- required_text(span, :span_id, @max_id_bytes),
         {:ok, parent_span_id} <- optional_text(span, :parent_span_id, @max_id_bytes),
         {:ok, scope} <- optional_text(span, :scope, @max_scope_bytes),
         {:ok, kind} <- member(span, :kind, @kinds),
         {:ok, name} <- required_text(span, :name, @max_label_bytes),
         {:ok, model} <- optional_text(span, :model, @max_label_bytes),
         {:ok, provider} <- optional_text(span, :provider, @max_label_bytes),
         {:ok, input} <- json(span, :input),
         {:ok, output} <- json(span, :output),
         {:ok, input_tokens} <- optional_int(span, :input_tokens, @int4_max),
         {:ok, output_tokens} <- optional_int(span, :output_tokens, @int4_max),
         {:ok, cache_read_tokens} <- optional_int(span, :cache_read_tokens, @int4_max),
         {:ok, cache_write_tokens} <- optional_int(span, :cache_write_tokens, @int4_max),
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
         cache_read_tokens: cache_read_tokens,
         cache_write_tokens: cache_write_tokens,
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

  defp required_text(span, field, max) do
    value = Map.get(span, field)

    if text?(value) and byte_size(value) <= max and String.trim(value) != "",
      do: {:ok, value},
      else: invalid(field)
  end

  defp optional_text(span, field, max \\ nil) do
    case Map.get(span, field) do
      nil -> {:ok, nil}
      value -> if text?(value) and within?(value, max), do: {:ok, value}, else: invalid(field)
    end
  end

  defp within?(_value, nil), do: true
  defp within?(value, max), do: byte_size(value) <= max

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

      # Rounded to the column's scale here: Postgres refuses a numeric whose scale is past
      # 16,383 before it would round it.
      %Decimal{} = cost ->
        if Decimal.inf?(cost) or Decimal.nan?(cost) or
             Decimal.compare(Decimal.abs(cost), @cost_limit) != :lt,
           do: invalid(:cost),
           else: {:ok, Decimal.round(cost, @cost_places)}

      _ ->
        invalid(:cost)
    end
  end

  defp started_at(span) do
    with %DateTime{calendar: Calendar.ISO} = dt <- Map.get(span, :started_at),
         {:ok, utc} <- DateTime.shift_zone(dt, "Etc/UTC"),
         true <- utc.year in 1..9_999 do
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
  Lists and maps nested more than 64 deep, an improper list and a Decimal of more than
  1,000 digits are refused too. The one check for jsonb written by `to_row/1` and by
  `Cupel.Datasets`.
  """
  @spec json?(term()) :: boolean()
  def json?(value), do: json?(value, @max_depth)

  defp json?(value, _depth) when is_binary(value), do: text?(value)
  defp json?(value, _depth) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp json?(value, _depth) when is_atom(value), do: value |> Atom.to_string() |> text?()
  defp json?(value, 0) when is_list(value) or (is_map(value) and not is_struct(value)), do: false
  defp json?(value, depth) when is_list(value), do: json_list?(value, depth - 1)

  defp json?(%Decimal{} = value, _depth),
    do: not (Decimal.inf?(value) or Decimal.nan?(value)) and printable?(value)

  defp json?(%module{}, _depth) when module in [DateTime, NaiveDateTime, Date, Time], do: true

  defp json?(value, depth) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {k, v} -> json_key?(k) and json?(v, depth - 1) end)

  defp json?(_, _depth), do: false

  # By hand rather than Enum.all?/2, which raises on an improper list.
  defp json_list?([], _depth), do: true
  defp json_list?([head | tail], depth), do: json?(head, depth) and json_list?(tail, depth)
  defp json_list?(_improper_tail, _depth), do: false

  # The digits Decimal.to_string(value, :normal) prints: the coefficient's, padded with
  # zeros out to the exponent on either side.
  defp printable?(%Decimal{coef: coef, exp: exp}) when is_integer(coef) and is_integer(exp),
    do: digits(coef) + abs(exp) <= @max_decimal_digits

  defp printable?(_), do: false

  # Integer.digits/1 of a huge integer is itself the cost being guarded against; the bit
  # length bounds the digit count from above (log10(2) < 0.302).
  defp digits(0), do: 1
  defp digits(n), do: div(bit_length(abs(n)) * 302, 1_000) + 1

  defp bit_length(n), do: byte_size(:binary.encode_unsigned(n)) * 8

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
