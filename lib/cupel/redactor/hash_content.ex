defmodule Cupel.Redactor.HashContent do
  @moduledoc """
  A `Cupel.Redactor` that replaces the text of the span's `:input`, `:output`, `:error`
  and `:attributes` with its hash.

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
  (`:role`, `:content`, `:parts`, `:type`) are treated like string keys.

  `:error` (a string, which can quote the host's values: an exception message, an
  inspected reason) is hashed whole.

  In `:attributes`, every value is walked as above (so every string in it is hashed,
  `"exception.stacktrace"` included, which an exporter-fed span may carry with a failed
  call's arguments) except the
  values of these top-level keys, which name the call rather than carry its content and
  stay readable:

    * Cupel's own: `"cupel.remote_parent_span_id"`
    * model and provider: `"gen_ai.request.model"`, `"gen_ai.response.model"`,
      `"gen_ai.provider.name"`, `"gen_ai.system"`, `"gen_ai.operation.name"`,
      `"gen_ai.output.type"`, `"llm.model_name"`, `"llm.provider"`, `"llm.system"`,
      `"openinference.span.kind"`
    * token counts and cost: `"gen_ai.usage.input_tokens"`, `"gen_ai.usage.output_tokens"`,
      `"gen_ai.usage.prompt_tokens"`, `"gen_ai.usage.completion_tokens"`,
      `"llm.token_count.prompt"`, `"llm.token_count.completion"`, `"llm.token_count.total"`,
      `"llm.cost.prompt"`, `"llm.cost.completion"`, `"llm.cost.total"`
    * finish reason and ids: `"gen_ai.response.finish_reasons"`, `"gen_ai.response.id"`,
      `"finish_reason"`, `"stop_reason"`, `"request_id"`
    * HTTP and error class: `"http.response.status_code"`, `"http.status_code"`,
      `"error.type"`

  An atom key matches by its string name. Numbers and booleans are never hashed, so a
  numeric attribute under any key (a temperature, a token count) stays readable anyway.
  The span's `:name`, `:model`, `:provider`, `:scope`, ids, kind, status, times, tokens and
  cost are never touched.

  Without a salt, a short text can be guessed by hashing candidates. A host storing PHI
  should set `:salt`.
  """

  @behaviour Cupel.Redactor

  @message_keys ["role", :role, "content", :content, "parts", :parts]

  # Values that hold no text; every other struct is walked like a map.
  @kept_structs [DateTime, NaiveDateTime, Date, Time, Decimal]

  # Top-level attribute keys whose values identify the call, not its content (G1). Listed in
  # the moduledoc; keep the two in step.
  @kept_attributes MapSet.new([
                     "cupel.remote_parent_span_id",
                     "gen_ai.request.model",
                     "gen_ai.response.model",
                     "gen_ai.provider.name",
                     "gen_ai.system",
                     "gen_ai.operation.name",
                     "gen_ai.output.type",
                     "llm.model_name",
                     "llm.provider",
                     "llm.system",
                     "openinference.span.kind",
                     "gen_ai.usage.input_tokens",
                     "gen_ai.usage.output_tokens",
                     "gen_ai.usage.prompt_tokens",
                     "gen_ai.usage.completion_tokens",
                     "llm.token_count.prompt",
                     "llm.token_count.completion",
                     "llm.token_count.total",
                     "llm.cost.prompt",
                     "llm.cost.completion",
                     "llm.cost.total",
                     "gen_ai.response.finish_reasons",
                     "gen_ai.response.id",
                     "finish_reason",
                     "stop_reason",
                     "request_id",
                     "http.response.status_code",
                     "http.status_code",
                     "error.type"
                   ])

  @impl Cupel.Redactor
  @doc """
  Hashes every string in `:input`, `:output` and `:error`, and in `:attributes` but for the
  allowlisted keys, under `opts[:salt]` if given.
  """
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    salt = Keyword.get(opts, :salt)

    span
    |> Map.take([:input, :output, :error])
    |> Map.new(fn {field, value} -> {field, walk(value, salt)} end)
    |> Map.merge(hash_attributes(span, salt))
    |> then(&Map.merge(span, &1))
  end

  defp hash_attributes(%{attributes: attributes}, salt)
       when is_map(attributes) and not is_struct(attributes) do
    %{
      attributes:
        Map.new(attributes, fn {key, value} ->
          if kept_attribute?(key), do: {key, value}, else: {key, walk(value, salt)}
        end)
    }
  end

  defp hash_attributes(%{attributes: attributes}, salt), do: %{attributes: walk(attributes, salt)}
  defp hash_attributes(_span, _salt), do: %{}

  defp kept_attribute?(key) when is_binary(key), do: MapSet.member?(@kept_attributes, key)

  defp kept_attribute?(key) when is_atom(key),
    do: MapSet.member?(@kept_attributes, Atom.to_string(key))

  defp kept_attribute?(_key), do: false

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
