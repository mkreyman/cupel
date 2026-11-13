defmodule Cupel.MCP.Result do
  @moduledoc false

  # Turns a tool's answer into the one text content item an MCP client receives, capped in
  # bytes (US-1.19 AC-1.19.7): an agent pays for every byte a tool returns. Strings longer
  # than 4,000 characters are cut; a result still over the cap loses rows from the end of
  # its list (`list_key`) and gains "truncated": true.

  @max_chars 4_000
  @ellipsis "…"

  @doc """
  The JSON text of `payload` (a map with atom or string keys) of at most `max_bytes`
  bytes. `list_key` names the list that is cut to the rows that fit; nil when the payload
  has none, in which case a payload over the cap becomes a short note saying so.
  """
  @spec encode(map() | {:text, String.t()}, atom() | nil, pos_integer()) :: String.t()
  def encode({:text, text}, _list_key, max_bytes) do
    if byte_size(text) <= max_bytes, do: text, else: too_large(max_bytes)
  end

  def encode(payload, list_key, max_bytes) do
    payload = cut_strings(payload)
    text = Jason.encode!(payload)

    cond do
      byte_size(text) <= max_bytes -> text
      list_key != nil and is_list(Map.get(payload, list_key)) -> fit(payload, list_key, max_bytes)
      true -> too_large(max_bytes)
    end
  end

  @doc "Cuts every string longer than 4,000 characters to 4,000 followed by \"…\", at any depth."
  @spec cut_strings(term()) :: term()
  def cut_strings(value) when is_binary(value) do
    if String.length(value) > @max_chars,
      do: String.slice(value, 0, @max_chars) <> @ellipsis,
      else: value
  end

  def cut_strings(%{__struct__: _} = struct), do: struct
  def cut_strings(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, cut_strings(v)} end)
  def cut_strings(list) when is_list(list), do: Enum.map(list, &cut_strings/1)
  def cut_strings(other), do: other

  # The largest prefix of the list that fits, found by bisection (each probe encodes once).
  defp fit(payload, key, max_bytes) do
    rows = Map.fetch!(payload, key)

    encode_n = fn n ->
      Jason.encode!(%{payload | key => Enum.take(rows, n)} |> Map.put(:truncated, true))
    end

    case bisect(encode_n, 0, length(rows) - 1, max_bytes, nil) do
      nil -> too_large(max_bytes)
      text -> text
    end
  end

  # Finds the largest n in lo..hi whose encoding fits; returns its text, or `best`.
  defp bisect(_encode_n, lo, hi, _max, best) when lo > hi, do: best

  defp bisect(encode_n, lo, hi, max, best) do
    mid = div(lo + hi, 2)
    text = encode_n.(mid)

    if byte_size(text) <= max,
      do: bisect(encode_n, mid + 1, hi, max, text),
      else: bisect(encode_n, lo, mid - 1, max, best)
  end

  defp too_large(max_bytes) do
    Jason.encode!(%{
      truncated: true,
      note: "The result is larger than mcp_max_result_bytes (#{max_bytes}); narrow the request."
    })
  end
end
