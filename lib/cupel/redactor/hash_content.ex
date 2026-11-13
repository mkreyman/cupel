defmodule Cupel.Redactor.HashContent do
  @moduledoc """
  A `Cupel.Redactor` that replaces the text of the span's `:input` and `:output` with its
  hash.

      {Cupel.Redactor.HashContent, salt: "a secret of your own"}

  Each hashed string becomes `"sha256:"` followed by 64 lowercase hex characters: the
  HMAC-SHA256 of the text under `:salt`, or its plain SHA-256 when no salt is given. The same
  text always hashes the same, so two traces of one prompt stay comparable.

  It fails closed: no string anywhere in `:input` or `:output` is stored in clear, except
  the keys that keep a message readable.

    * A message is a map with a `"role"`, `"content"` or `"parts"` key. Its `"role"` stays.
    * A `"content"` string is hashed. When the content is a list of parts, each part's
      `"type"` stays and every other string in it (`"text"`, an image URL) is hashed.
    * A `"parts"` list (the OpenTelemetry GenAI shape): every value of each part except
      `"type"` is hashed. A string is hashed as it is; any other value is JSON-encoded,
      then hashed.
    * Every other string, at any depth, is hashed: a bare string in a list, the values of
      a wrapper map such as `%{"messages" => [...]}`, a message's other keys
      (`"tool_calls"`, `"name"`). Messages inside a wrapper are still recognised, so their
      role stays readable.

  Map keys, numbers, booleans, `nil`, atoms and `DateTime`, `NaiveDateTime`, `Date`,
  `Time` and `Decimal` values are left as they are. Any other struct becomes a plain map
  (`Map.from_struct/1`) whose strings are hashed like those of a map that is not a message. Atom keys
  (`:role`, `:content`, `:parts`, `:type`) are treated like string keys. Other span fields
  are never touched.

  Without a salt, a short text can be guessed by hashing candidates. A host storing PHI
  should set `:salt`.
  """

  @behaviour Cupel.Redactor

  @message_keys ["role", :role, "content", :content, "parts", :parts]

  # Values that hold no text; every other struct is walked like a map.
  @kept_structs [DateTime, NaiveDateTime, Date, Time, Decimal]

  @impl Cupel.Redactor
  @doc "Hashes every string in `:input` and `:output`, under `opts[:salt]` if given."
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    salt = Keyword.get(opts, :salt)

    span
    |> Map.take([:input, :output])
    |> Map.new(fn {field, value} -> {field, walk(value, salt)} end)
    |> then(&Map.merge(span, &1))
  end

  # Every string leaf is hashed; a map that looks like a message keeps its role.
  defp walk(text, salt) when is_binary(text), do: hash(text, salt)
  defp walk(list, salt) when is_list(list), do: Enum.map(list, &walk(&1, salt))
  defp walk(%module{} = value, _salt) when module in @kept_structs, do: value

  # Any other struct could carry text, so it becomes a plain map, hashed like one that is
  # not a message (its fields are never read as a role).
  defp walk(%_{} = struct, salt), do: struct |> Map.from_struct() |> walk_values(salt)

  defp walk(map, salt) when is_map(map) do
    if Enum.any?(@message_keys, &Map.has_key?(map, &1)) do
      hash_message(map, salt)
    else
      walk_values(map, salt)
    end
  end

  defp walk(value, _salt), do: value

  defp walk_values(map, salt), do: Map.new(map, fn {key, value} -> {key, walk(value, salt)} end)

  defp hash_message(message, salt) do
    Map.new(message, fn
      {key, _} = role when key in ["role", :role] -> role
      {key, value} when key in ["content", :content] -> {key, hash_content(value, salt)}
      {key, parts} when key in ["parts", :parts] -> {key, hash_parts(parts, salt)}
      {key, value} -> {key, walk(value, salt)}
    end)
  end

  defp hash_content(parts, salt) when is_list(parts) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) -> keep_type(part, &walk(&1, salt))
      other -> walk(other, salt)
    end)
  end

  defp hash_content(value, salt), do: walk(value, salt)

  defp hash_parts(parts, salt) when is_list(parts) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) -> keep_type(part, &hash(encode(&1), salt))
      other -> walk(other, salt)
    end)
  end

  defp hash_parts(value, salt), do: walk(value, salt)

  defp keep_type(part, fun) do
    Map.new(part, fn
      {key, _} = type when key in ["type", :type] -> type
      {key, value} -> {key, fun.(value)}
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
