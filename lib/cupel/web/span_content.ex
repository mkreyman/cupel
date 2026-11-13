defmodule Cupel.Web.SpanContent do
  @moduledoc false

  # Turns one span field (input, output, error) into what the trace detail panel renders,
  # with no field over @max_bytes of text (US-1.12 AC-1.12.4, AC-1.12.9). The cut happens
  # here, when the panel assigns are built, so the LiveView diff never carries more.
  #
  #   * a list of messages, or one message (a map with "role" and "content" or "parts"),
  #     becomes one block per message; a part of type "text" shows its "content" as text,
  #     any other part as pretty JSON
  #   * the writer's truncation marker (%{"cupel.truncated" => true, "bytes", "head"})
  #     shows its head
  #   * the writer's headless marker (%{"cupel.truncated" => true, "bytes"}, kept for a
  #     struct, a tuple or another term that is not plain JSON, US-1.18 AC-1.18.6) shows no
  #     blocks, only a note with the size the writer recorded
  #   * a string shows as itself; any other value as pretty JSON, or compact JSON when it
  #     nests deeper than @max_depth (pretty JSON of a deep value is quadratic in its depth)
  #
  # Text is cut on a UTF-8 boundary. A cut, or a marker, adds a note with the KB shown and
  # the KB the value had.

  @max_bytes 102_400
  @max_depth 32

  @typedoc "A piece of a block: plain text, or pretty-printed JSON."
  @type piece :: {:text, String.t()} | {:json, String.t()}

  @typedoc "One message (`role`, `pieces`) or one preformatted value."
  @type block :: {:message, String.t(), [piece()]} | {:pre, String.t()}

  @typedoc """
  The note under a field: how much of a cut value is shown, or, for a headless marker,
  only the size the writer recorded.
  """
  @type note ::
          %{shown_kb: non_neg_integer(), total_kb: non_neg_integer()}
          | %{size_kb: non_neg_integer()}

  @typedoc "What the panel renders for one field."
  @type t :: %{blocks: [block()], note: nil | note()}

  @doc "The byte limit on one field's rendered text."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The nesting depth past which a value shows as compact JSON instead of pretty JSON."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The panel content of `value`, or nil when there is nothing to show."
  @spec build(term()) :: t() | nil
  def build(nil), do: nil

  def build(%{"cupel.truncated" => true, "head" => head} = marker) when is_binary(head) do
    total =
      case marker["bytes"] do
        n when is_integer(n) and n >= 0 -> n
        _ -> byte_size(head)
      end

    {[{:pre, [{:text, text}]}], shown} = cut([{:pre, [{:text, head}]}])
    %{blocks: [{:pre, text}], note: note(shown, max(total, shown))}
  end

  def build(%{"cupel.truncated" => true, "bytes" => bytes} = marker)
      when is_integer(bytes) and bytes >= 0 and map_size(marker) == 2 do
    %{blocks: [], note: %{size_kb: kb(bytes)}}
  end

  def build(value) do
    raw = blocks(value)
    total = raw |> Enum.flat_map(&pieces/1) |> Enum.reduce(0, &(piece_size(&1) + &2))
    {blocks, shown} = cut(raw)

    %{
      blocks: Enum.map(blocks, &flatten/1),
      note: if(shown < total, do: note(shown, total))
    }
  end

  defp blocks(value) do
    cond do
      message?(value) ->
        [message(value)]

      is_list(value) and value != [] and Enum.all?(value, &message?/1) ->
        Enum.map(value, &message/1)

      is_binary(value) ->
        [{:pre, [{:text, value}]}]

      true ->
        [{:pre, [{:text, json(value)}]}]
    end
  end

  defp message?(%{"role" => _} = m), do: Map.has_key?(m, "content") or is_list(m["parts"])
  defp message?(_), do: false

  defp message(%{"role" => role} = m) do
    pieces =
      case m do
        %{"content" => content} when is_binary(content) -> [{:text, content}]
        %{"content" => nil, "parts" => parts} when is_list(parts) -> Enum.map(parts, &part/1)
        %{"content" => nil} -> []
        %{"content" => content} -> [{:json, json(content)}]
        %{"parts" => parts} -> Enum.map(parts, &part/1)
      end

    {:message, role_text(role), pieces}
  end

  defp part(%{"type" => "text", "content" => text}) when is_binary(text), do: {:text, text}
  defp part(part), do: {:json, json(part)}

  defp role_text(role) when is_binary(role), do: role
  defp role_text(role), do: json(role)

  # Pretty JSON indents each line by its depth, so its size grows with the square of the
  # depth: a 4,000-deep list of 8 KB became 32 MB before the cut (hardening #11 item 17). A
  # value nested deeper than @max_depth shows as compact JSON, whose size is linear.
  defp json(value) do
    pretty? = not deeper_than?(value, @max_depth)
    Jason.encode!(value, pretty: pretty?)
  rescue
    _ ->
      pretty? = not deeper_than?(value, @max_depth)
      inspect(value, pretty: pretty?, limit: :infinity, printable_limit: :infinity)
  end

  # Whether `value` nests more than `limit` non-empty lists, maps or tuples. A path stops as
  # soon as it passes the limit, so no value is read deeper than `limit` + 1 levels.
  defp deeper_than?(_value, limit) when limit < 0, do: true

  defp deeper_than?(value, limit) when is_map(value) do
    value
    |> Map.drop([:__struct__])
    |> Enum.any?(fn {_key, v} -> deeper_than?(v, limit - 1) end)
  end

  defp deeper_than?(value, limit) when is_list(value), do: elements_deeper_than?(value, limit - 1)

  defp deeper_than?(value, limit) when is_tuple(value),
    do: elements_deeper_than?(Tuple.to_list(value), limit - 1)

  defp deeper_than?(_value, _limit), do: false

  # Walks a list by hand, so an improper tail counts as one more element instead of raising.
  defp elements_deeper_than?([], _limit), do: false

  defp elements_deeper_than?([head | tail], limit),
    do: deeper_than?(head, limit) or elements_deeper_than?(tail, limit)

  defp elements_deeper_than?(tail, limit), do: deeper_than?(tail, limit)

  defp pieces({:message, _role, pieces}), do: pieces
  defp pieces({:pre, pieces}), do: pieces

  defp piece_size({_, text}), do: byte_size(text)

  # Cuts the blocks' text to @max_bytes in order; blocks past the budget are dropped.
  defp cut(blocks) do
    {kept, shown} =
      Enum.reduce(blocks, {[], 0}, fn block, {acc, used} ->
        if used >= @max_bytes do
          {acc, used}
        else
          {block, used} = cut_block(block, used)
          {[block | acc], used}
        end
      end)

    {Enum.reverse(kept), shown}
  end

  defp cut_block({:message, role, pieces}, used) do
    {pieces, used} = cut_pieces(pieces, used)
    {{:message, role, pieces}, used}
  end

  defp cut_block({:pre, pieces}, used) do
    {pieces, used} = cut_pieces(pieces, used)
    {{:pre, pieces}, used}
  end

  defp cut_pieces(pieces, used) do
    {kept, used} =
      Enum.reduce(pieces, {[], used}, fn {kind, text}, {acc, used} ->
        if used >= @max_bytes do
          {acc, used}
        else
          text = utf8_prefix(text, @max_bytes - used)
          {[{kind, text} | acc], used + byte_size(text)}
        end
      end)

    {Enum.reverse(kept), used}
  end

  defp flatten({:pre, pieces}), do: {:pre, Enum.map_join(pieces, "\n", &elem(&1, 1))}
  defp flatten(message), do: message

  # The longest prefix of `text` of at most `limit` bytes that ends on a character boundary.
  defp utf8_prefix(text, limit) when byte_size(text) <= limit, do: text

  defp utf8_prefix(text, limit) do
    prefix = binary_part(text, 0, limit)
    back_to_valid(prefix, 0)
  end

  defp back_to_valid(prefix, dropped) when dropped >= 4 or prefix == "", do: prefix

  defp back_to_valid(prefix, dropped) do
    if String.valid?(prefix),
      do: prefix,
      else: back_to_valid(binary_part(prefix, 0, byte_size(prefix) - 1), dropped + 1)
  end

  defp note(shown, total), do: %{shown_kb: kb(shown), total_kb: kb(total)}

  defp kb(bytes), do: div(bytes + 512, 1024)
end
