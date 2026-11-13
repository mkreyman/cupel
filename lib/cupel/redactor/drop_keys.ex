defmodule Cupel.Redactor.DropKeys do
  @moduledoc """
  A `Cupel.Redactor` that removes map entries by key.

      {Cupel.Redactor.DropKeys, keys: ["api_key", :ssn]}

  Every map entry whose key, compared as a string, is in `:keys` is removed, at any depth of
  the span's `:input`, `:output` and `:attributes`, inside lists as well as maps. Structs
  are values and are not walked. DropKeys does not cover error text: `:error` and the
  `"exception.stacktrace"` attribute are strings, which have no keys, so they are never
  touched. Cupel keeps a failed call's arguments and matched values out of both (frames
  show arity, a `MatchError` shows the term's shape), but an exception's own message is
  stored as raised (cut to 1 KB): pair DropKeys with `Cupel.Redactor.Mask` or
  `Cupel.Redactor.HashContent` when that text can carry sensitive values. Other fields are
  never touched.
  """

  @behaviour Cupel.Redactor

  @fields [:input, :output, :attributes]

  @impl Cupel.Redactor
  @doc "Removes the entries named by `opts[:keys]` (default `[]`)."
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    keys =
      opts
      |> Keyword.get(:keys, [])
      |> Enum.map(&key_string/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if MapSet.size(keys) == 0 do
      span
    else
      span
      |> Map.take(@fields)
      |> Map.new(fn {field, value} -> {field, drop(value, keys)} end)
      |> then(&Map.merge(span, &1))
    end
  end

  defp drop(%_{} = struct, _keys), do: struct

  defp drop(map, keys) when is_map(map) do
    for {key, value} <- map, not MapSet.member?(keys, key_string(key)), into: %{} do
      {key, drop(value, keys)}
    end
  end

  defp drop(list, keys) when is_list(list), do: Enum.map(list, &drop(&1, keys))
  defp drop(value, _keys), do: value

  # Keys that have no string form (a tuple, a map) never match.
  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_atom(key), do: Atom.to_string(key)
  defp key_string(key) when is_integer(key), do: Integer.to_string(key)
  defp key_string(_key), do: nil
end
