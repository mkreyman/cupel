defmodule Cupel.Redactor.HashContent do
  @moduledoc """
  A `Cupel.Redactor` that replaces message content with its hash.

      {Cupel.Redactor.HashContent, salt: "a secret of your own"}

  In the span's `:input` and `:output`, each message's content becomes `"sha256:"` followed
  by 64 lowercase hex characters: the HMAC-SHA256 of the text under `:salt`, or its plain
  SHA-256 when no salt is given. The same text always hashes the same, so two traces of one
  prompt stay comparable.

  What is hashed:

    * a message map's `"content"` string; when the content is a list of parts, each part's
      `"text"` string (the part's other keys, such as `"type"`, stay);
    * a message map's `"parts"` list (the OpenTelemetry GenAI shape): every value of each
      part except `"type"`. A string is hashed as it is; any other value is JSON-encoded,
      then hashed;
    * an `:input` or `:output` that is itself a string, whole.

  Atom keys (`:content`, `:parts`, `:text`, `:type`) are treated like string keys. Other
  fields are never touched.

  Without a salt, a short text can be guessed by hashing candidates. A host storing PHI
  should set `:salt`.
  """

  @behaviour Cupel.Redactor

  @impl Cupel.Redactor
  @doc "Hashes the message content in `:input` and `:output`, under `opts[:salt]` if given."
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    salt = Keyword.get(opts, :salt)

    span
    |> Map.take([:input, :output])
    |> Map.new(fn {field, value} -> {field, hash_field(value, salt)} end)
    |> then(&Map.merge(span, &1))
  end

  defp hash_field(text, salt) when is_binary(text), do: hash(text, salt)
  defp hash_field(list, salt) when is_list(list), do: Enum.map(list, &hash_message(&1, salt))
  defp hash_field(value, salt), do: hash_message(value, salt)

  defp hash_message(%_{} = struct, _salt), do: struct

  defp hash_message(message, salt) when is_map(message) do
    Map.new(message, fn
      {key, value} when key in ["content", :content] ->
        {key, hash_content(value, salt)}

      {key, parts} when key in ["parts", :parts] and is_list(parts) ->
        {key, hash_parts(parts, salt)}

      other ->
        other
    end)
  end

  defp hash_message(value, _salt), do: value

  defp hash_content(text, salt) when is_binary(text), do: hash(text, salt)

  defp hash_content(parts, salt) when is_list(parts) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) ->
        Map.new(part, fn
          {key, text} when key in ["text", :text] and is_binary(text) -> {key, hash(text, salt)}
          other -> other
        end)

      other ->
        other
    end)
  end

  defp hash_content(value, _salt), do: value

  defp hash_parts(parts, salt) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) ->
        Map.new(part, fn
          {key, _} = type when key in ["type", :type] -> type
          {key, value} -> {key, hash(encode(value), salt)}
        end)

      other ->
        other
    end)
  end

  defp encode(text) when is_binary(text), do: text

  # A value Jason cannot encode is still hashed, never stored in clear.
  defp encode(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  defp hash(text, nil), do: "sha256:" <> hex(:crypto.hash(:sha256, text))
  defp hash(text, salt), do: "sha256:" <> hex(:crypto.mac(:hmac, :sha256, salt, text))

  defp hex(digest), do: Base.encode16(digest, case: :lower)
end
