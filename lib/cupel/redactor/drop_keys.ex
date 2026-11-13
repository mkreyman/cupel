defmodule Cupel.Redactor.DropKeys do
  @moduledoc """
  A `Cupel.Redactor` that removes map entries by key.

      {Cupel.Redactor.DropKeys, keys: ["api_key", :ssn]}

  Every map entry whose key, compared as a string, is in `:keys` is removed, at any depth of
  the span's `:input`, `:output` and `:attributes`, inside lists as well as maps. Structs
  are values and are not walked.

  A string whose text is a JSON object or array (OpenAI's `tool_calls[].function.arguments`,
  an exporter attribute such as `llm.invocation_parameters`) is decoded, its entries are
  dropped the same way at any depth, JSON strings inside it included, and it is encoded
  again. Such a string is rewritten only when an entry was dropped, so whitespace and key
  order change only then; any other string is kept byte for byte, except one that does not
  decode (below). JSON in other forms
  (embedded in prose, base64, a YAML or form-encoded body) is not recognised.

  A string that starts like a JSON object or array and holds a configured key's text (or a
  `\\u` escape, which could spell one) but does not decode, such as tool-call arguments cut
  off at `max_tokens` or JSON with a trailing comma, cannot have the entry removed, so it is
  replaced as a whole by `"[DropKeys: undecodable JSON removed]"`.

  DropKeys does not cover error text: `:error` and the `"exception.stacktrace"` attribute
  are plain strings, so they are never touched. For Cupel's own span capture
  (`Cupel.trace/3`, `Cupel.span/3`, eval tasks and scorers) the error text never quotes the
  values the failed call handled: frames show arity, an exception (Elixir's or a
  dependency's, such as Ecto's or Postgrex's) is described by the shape of its fields, and
  only a message raised in the host application's own code (the application of the
  instance's repo) is stored as raised (cut to 1 KB). A span from `Cupel.OpenTelemetry.Exporter` stores the OTel status
  message as the host sent it. Pair DropKeys with `Cupel.Redactor.Mask` or
  `Cupel.Redactor.HashContent` when that text can carry sensitive values. Other fields are
  never touched.
  """

  @behaviour Cupel.Redactor

  @fields [:input, :output, :attributes]
  @undecodable "[DropKeys: undecodable JSON removed]"

  @impl Cupel.Redactor
  @doc "Removes the entries named by `opts[:keys]` (default `[]`)."
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    names =
      opts
      |> Keyword.get(:keys, [])
      |> Enum.map(&key_string/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if names == [] do
      span
    else
      keys = %{set: MapSet.new(names), hint: hint(names)}

      span
      |> Map.take(@fields)
      |> Map.new(fn {field, value} -> {field, drop(value, keys)} end)
      |> then(&Map.merge(span, &1))
    end
  end

  defp drop(%_{} = struct, _keys), do: struct

  defp drop(map, keys) when is_map(map) do
    for {key, value} <- map, not MapSet.member?(keys.set, key_string(key)), into: %{} do
      {key, drop(value, keys)}
    end
  end

  defp drop(list, keys) when is_list(list), do: Enum.map(list, &drop(&1, keys))
  defp drop(string, keys) when is_binary(string), do: drop_in_json(string, keys)
  defp drop(value, _keys), do: value

  # Only a string that starts like a JSON container and holds a key's text (or a \u escape,
  # which could spell one) is decoded, so ordinary content costs one scan. If such a string
  # does not decode (arguments cut off at max_tokens, a trailing comma), the key's value
  # cannot be dropped from it, so the whole string is replaced: fail closed (hardening #12
  # review 2).
  defp drop_in_json(string, keys) do
    with true <- json_container?(string),
         true <- :binary.match(string, keys.hint) != :nomatch do
      case Jason.decode(string) do
        {:ok, decoded} -> encode_dropped(string, decoded, keys)
        {:error, _} -> @undecodable
      end
    else
      _ -> string
    end
  end

  defp encode_dropped(string, decoded, keys) do
    case drop(decoded, keys) do
      ^decoded -> string
      # Decoded JSON always encodes; if it ever did not, raising fails the span closed.
      dropped -> Jason.encode!(dropped)
    end
  end

  defp json_container?(string) do
    case String.trim_leading(string) do
      "{" <> _ -> true
      "[" <> _ -> true
      _ -> false
    end
  end

  # A key's bare text, so a key inside JSON nested in a JSON string (its quotes escaped)
  # still hints. JSON may also spell any character as \uXXXX, and a key holding a quote,
  # backslash, slash or control character in other escaped forms, so those make any
  # backslash a hint. An empty key is spelled `""` (or `\"\"`, nested).
  defp hint(names) do
    escapable? = Enum.any?(names, &(&1 == "" or String.match?(&1, ~r{["\\/\x00-\x1f]})))
    escape = if escapable?, do: "\\", else: "\\u"
    texts = Enum.map(names, fn name -> if name == "", do: ~s(""), else: name end)
    :binary.compile_pattern([escape | texts])
  end

  # Keys that have no string form (a tuple, a map) never match.
  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_atom(key), do: Atom.to_string(key)
  defp key_string(key) when is_integer(key), do: Integer.to_string(key)
  defp key_string(_key), do: nil
end
