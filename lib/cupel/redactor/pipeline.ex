defmodule Cupel.Redactor.Pipeline do
  @moduledoc false

  # What every write of host content goes through: the instance's redactors (Redactor.run/2),
  # then the max_field_bytes bound (prepare/2). All of it runs in the process that writes:
  # for a span the caller of Cupel.Writer.enqueue/2, so the single writer never pays for it
  # and its mailbox never holds an unbounded field (hardening #11 item 9); examples
  # (Cupel.Datasets) and results (Cupel.Evals) before their insert (gap analysis G2, G3).
  #
  # The bound replaces a value larger than max_field_bytes with a marker holding its size and
  # a head, so one huge prompt never fills the buffer or a row. A non-binary's size is its
  # :erlang.external_size/1, which counts a binary by its length and walks the term once
  # without printing it. Its head is the start of its JSON only when it is plain JSON
  # (plain_json?/1); any other value (a struct, a tuple), which a redactor may have passed
  # through unchanged and which the store would refuse whole, gets no head, so the marker
  # never carries its content to storage. Text that must stay text (a span's or a result's
  # error) is cut to its first max_field_bytes bytes instead, with a note of its size, and
  # name, model and provider, which a model can choose (a tool span's name), to 1 KB.
  # scope is not cut: two long scopes cut to one prefix would merge two tenants, so
  # Cupel.Span.to_row/1 refuses one over 1 KB instead.

  alias Cupel.Config
  alias Cupel.Redactor

  @content_fields [:input, :output, :attributes]
  @label_fields [:name, :model, :provider]
  @max_label_bytes 1_024

  @doc """
  Runs `config.redactors` over `span`, then bounds every field (`bound/2`). Returns
  `{:ok, span}`, or `{:error, {module, reason}}` for the first redactor that fails.
  """
  @spec prepare(Cupel.span_map(), Config.t()) ::
          {:ok, Cupel.span_map()} | {:error, {module(), Redactor.reason()}}
  def prepare(span, %Config{} = config) do
    with {:ok, redacted} <- Redactor.run(span, config.redactors) do
      {:ok, bound(redacted, config.max_field_bytes)}
    end
  end

  @doc """
  A span map for content that is not a span (an example, a result), so a redactor written
  for spans sees the shape it expects: `fields` over a span of kind `:other` with no ids.
  """
  @spec content_span(map()) :: Cupel.span_map()
  def content_span(fields) do
    Map.merge(
      %{
        trace_id: nil,
        span_id: nil,
        parent_span_id: nil,
        scope: nil,
        kind: :other,
        name: "cupel.content",
        model: nil,
        provider: nil,
        input: nil,
        output: nil,
        input_tokens: nil,
        output_tokens: nil,
        cache_read_tokens: nil,
        cache_write_tokens: nil,
        cost: nil,
        status: :ok,
        error: nil,
        started_at: nil,
        duration_us: nil,
        attributes: %{}
      },
      fields
    )
  end

  @doc """
  Bounds `:input`, `:output` and `:attributes` (`value/2`) and `:error` (`text/2`) to `max`
  bytes, and `:name`, `:model` and `:provider` to 1 KB (`text/2`).
  """
  @spec bound(map(), pos_integer()) :: map()
  def bound(span, max) do
    span =
      Enum.reduce(@content_fields, span, fn key, acc ->
        case acc do
          %{^key => value} when not is_nil(value) -> %{acc | key => value(value, max)}
          _ -> acc
        end
      end)

    span =
      Enum.reduce(@label_fields, span, fn key, acc ->
        case acc do
          %{^key => value} when is_binary(value) -> %{acc | key => text(value, @max_label_bytes)}
          _ -> acc
        end
      end)

    case span do
      %{error: error} when is_binary(error) -> %{span | error: text(error, max)}
      _ -> span
    end
  end

  @doc "`value` itself when within `max` bytes, else the truncation marker."
  @spec value(term(), pos_integer()) :: term()
  def value(value, max) when is_binary(value) do
    if byte_size(value) > max, do: marker(value, max), else: value
  end

  def value(value, max) do
    bytes = :erlang.external_size(value)

    cond do
      bytes <= max -> value
      plain_json?(value) -> json_marker(value, bytes, max)
      true -> %{"cupel.truncated" => true, "bytes" => bytes}
    end
  end

  @doc """
  `text` itself when within `max` bytes, else its first `max` bytes (valid UTF-8 when the
  text was) followed by `" ... (truncated, N bytes)"`.
  """
  @spec text(String.t(), pos_integer()) :: String.t()
  def text(text, max) when is_binary(text) do
    if byte_size(text) > max,
      do: head(text, max) <> " ... (truncated, #{byte_size(text)} bytes)",
      else: text
  end

  # The head is copied, so the marker does not keep the whole original binary alive.
  defp marker(binary, max) do
    %{"cupel.truncated" => true, "bytes" => byte_size(binary), "head" => head(binary, max)}
  end

  defp json_marker(value, bytes, max) do
    case Jason.encode(value) do
      {:ok, json} -> %{"cupel.truncated" => true, "bytes" => bytes, "head" => head(json, max)}
      {:error, _} -> %{"cupel.truncated" => true, "bytes" => bytes}
    end
  end

  defp head(binary, max) do
    binary |> binary_part(0, min(max, byte_size(binary))) |> utf8_prefix(3) |> :binary.copy()
  end

  # Maps with string or atom keys, lists, strings, numbers, booleans and nil, at any depth:
  # the shapes every bundled redactor walks. No struct, tuple or other atom.
  defp plain_json?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp plain_json?(list) when is_list(list), do: plain_list?(list)

  defp plain_json?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> (is_binary(k) or is_atom(k)) and plain_json?(v) end)

  defp plain_json?(_), do: false

  # By hand rather than Enum.all?/2, which raises on an improper list.
  defp plain_list?([]), do: true
  defp plain_list?([head | tail]), do: plain_json?(head) and plain_list?(tail)
  defp plain_list?(_improper_tail), do: false

  # Drops the bytes of a character cut at the end (at most 3), so the head is valid UTF-8
  # whenever the original was.
  defp utf8_prefix(head, 0), do: head

  defp utf8_prefix(head, tries) do
    if String.valid?(head) or head == "",
      do: head,
      else: utf8_prefix(binary_part(head, 0, byte_size(head) - 1), tries - 1)
  end
end
