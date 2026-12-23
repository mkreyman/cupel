defmodule Cupel.Redactor.HashContent do
  @moduledoc """
  A `Cupel.Redactor` that replaces the text of the span's `:input`, `:output`, `:error`
  and `:attributes` with its hash.

      {Cupel.Redactor.HashContent, salt: "a secret of your own"}

  Each hashed string becomes `"sha256:"` followed by 64 lowercase hex characters: the
  HMAC-SHA256 of the text under `:salt`, or its plain SHA-256 when no salt is given. The same
  text always hashes the same, so two traces of one prompt stay comparable.

  Every string in `:input` and `:output` is hashed, values and map keys alike, except what
  keeps a message readable:

    * A message is a map with a `"role"`, `"content"` or `"parts"` key. Its own keys stay.
      Its `"role"` stays when it is one of `"system"`, `"user"`, `"assistant"`, `"tool"`,
      `"function"`, `"developer"` or `"model"` (or an atom); any other role is hashed.
    * A `"content"` string is hashed. When the content is a list of parts, each part's
      keys stay, its `"type"` stays when it is a short lowercase name such as `"text"` or
      `"image_url"` (any other type is hashed), and every other string in it (`"text"`, an
      image URL) is hashed.
    * A `"parts"` list (the OpenTelemetry GenAI shape): every value of each part except
      `"type"` is hashed. A string is hashed as it is; any other value is JSON-encoded,
      then hashed.
    * Every other string, at any depth, is hashed: a bare string in a list, a message's
      other values (`"tool_calls"`, `"name"`), and both the keys and the values of a map
      that is not a message (a wrapper such as `%{"messages" => [...]}`, a tool result
      shaped `%{"Jane Doe" => ...}`). Messages inside a wrapper are still recognised, so
      their role stays readable.

  Numbers, booleans, `nil`, atoms (atom keys included) and `DateTime`, `NaiveDateTime`,
  `Date`, `Time` and `Decimal` values are left as they are by default. A record number or
  a date of birth is content too: with `hash_numbers: true`, integers, floats and decimals
  (and number keys) are hashed as their text (`"1234567"`, `"1.5"`, `"2.50"`); with
  `hash_dates: true`, the four date and time structs are hashed as their ISO 8601 text.
  Booleans and `nil` are never hashed. Any other struct becomes a plain map
  (`Map.from_struct/1`) whose values are hashed like those of a map that is not a message;
  its atom keys stay. Atom keys (`:role`, `:content`, `:parts`, `:type`) are treated like
  string keys.

  `:error` (a string, which can quote the host's values: an exception message, an
  inspected reason) is hashed whole.

  In `:attributes`, the top-level keys are attribute names and stay, and every value is
  walked as above (so every string in it is hashed, nested map keys included, and
  `"exception.stacktrace"`, which an exporter-fed span may carry with a failed call's
  arguments) except the values of these top-level keys, which name the call rather than
  carry its content and stay readable:

    * Cupel's own: `"cupel.remote_parent_span_id"`
    * model and provider: `"gen_ai.request.model"`, `"gen_ai.response.model"`,
      `"gen_ai.provider.name"`, `"gen_ai.system"`, `"gen_ai.operation.name"`,
      `"gen_ai.output.type"`, `"llm.model_name"`, `"llm.provider"`, `"llm.system"`,
      `"openinference.span.kind"`
    * token counts and cost: `"gen_ai.usage.input_tokens"`, `"gen_ai.usage.output_tokens"`,
      `"gen_ai.usage.prompt_tokens"`, `"gen_ai.usage.completion_tokens"`,
      `"gen_ai.usage.cache_read.input_tokens"`, `"gen_ai.usage.cache_write.input_tokens"`,
      `"llm.token_count.prompt"`, `"llm.token_count.completion"`, `"llm.token_count.total"`,
      `"llm.cost.prompt"`, `"llm.cost.completion"`, `"llm.cost.total"`
    * finish reason and ids: `"gen_ai.response.finish_reasons"`, `"gen_ai.response.id"`,
      `"finish_reason"`, `"stop_reason"`, `"request_id"`
    * HTTP and error class: `"http.response.status_code"`, `"http.status_code"`,
      `"error.type"`

  An atom key matches by its string name. Without `hash_numbers: true`, a numeric
  attribute under any key (a temperature, a token count) stays readable. The span's
  `:name`, `:model`, `:provider`, `:scope`, ids, kind, status, times, tokens and cost are
  never touched.

  Without a salt, a short text can be guessed by hashing candidates, and a number or a
  date far more easily. A host storing PHI should set `:salt`.
  """

  @behaviour Cupel.Redactor

  @message_keys ["role", :role, "content", :content, "parts", :parts]

  # Values that hold no text; every other struct is walked like a map.
  @kept_structs [DateTime, NaiveDateTime, Date, Time, Decimal]

  # Top-level attribute keys whose values identify the call, not its content (G1). Listed in
  # the moduledoc; keep the two in step. The groupable ones have few distinct values and
  # stay in the attributes whatever recorded the span, so usage can be summed by them (#17
  # item 2). Not groupable: a count, a cost or an id (a group per call), and the keys
  # Cupel.OpenTelemetry.Exporter moves into span fields (model, provider, error.type).
  @groupable_attributes [
    "gen_ai.operation.name",
    "gen_ai.output.type",
    "gen_ai.response.finish_reasons",
    "finish_reason",
    "stop_reason",
    "http.response.status_code",
    "http.status_code"
  ]
  @kept_attributes MapSet.new(
                     @groupable_attributes ++
                       [
                         "cupel.remote_parent_span_id",
                         "gen_ai.request.model",
                         "gen_ai.response.model",
                         "gen_ai.provider.name",
                         "gen_ai.system",
                         "llm.model_name",
                         "llm.provider",
                         "llm.system",
                         "openinference.span.kind",
                         "error.type",
                         "gen_ai.usage.input_tokens",
                         "gen_ai.usage.output_tokens",
                         "gen_ai.usage.prompt_tokens",
                         "gen_ai.usage.completion_tokens",
                         "gen_ai.usage.cache_read.input_tokens",
                         "gen_ai.usage.cache_write.input_tokens",
                         "llm.token_count.prompt",
                         "llm.token_count.completion",
                         "llm.token_count.total",
                         "llm.cost.prompt",
                         "llm.cost.completion",
                         "llm.cost.total",
                         "gen_ai.response.id",
                         "request_id"
                       ]
                   )

  # Roles that name a speaker; any other role value is hashed like content.
  @known_roles ["system", "user", "assistant", "tool", "function", "developer", "model"]

  # A part's type stays when it reads like a type name ("text", "image_url").
  @type_name ~r/\A[a-z][a-z0-9_]{0,31}\z/

  @time_structs [DateTime, NaiveDateTime, Date, Time]

  @doc false
  # The kept attribute keys usage can be grouped by (Cupel.Store.usage/1, MCP usage_summary).
  @spec groupable_attributes() :: [String.t()]
  def groupable_attributes, do: @groupable_attributes

  @impl Cupel.Redactor
  @doc """
  Hashes every string in `:input`, `:output` and `:error`, the string keys of every map
  there that is not a message, and the same in `:attributes` but for the allowlisted keys,
  under `opts[:salt]` if given. `hash_numbers: true` and `hash_dates: true` hash numbers
  and date and time values too.
  """
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    ctx = %{
      salt: Keyword.get(opts, :salt),
      numbers?: Keyword.get(opts, :hash_numbers, false) == true,
      dates?: Keyword.get(opts, :hash_dates, false) == true
    }

    span
    |> Map.take([:input, :output, :error])
    |> Map.new(fn {field, value} -> {field, walk(value, ctx)} end)
    |> Map.merge(hash_attributes(span, ctx))
    |> then(&Map.merge(span, &1))
  end

  # A top-level attribute key is the attribute's name, chosen by code, and stays.
  defp hash_attributes(%{attributes: attributes}, ctx)
       when is_map(attributes) and not is_struct(attributes) do
    %{
      attributes:
        Map.new(attributes, fn {key, value} ->
          if kept_attribute?(key), do: {key, value}, else: {key, walk(value, ctx)}
        end)
    }
  end

  defp hash_attributes(%{attributes: attributes}, ctx), do: %{attributes: walk(attributes, ctx)}
  defp hash_attributes(_span, _ctx), do: %{}

  defp kept_attribute?(key) when is_binary(key), do: MapSet.member?(@kept_attributes, key)

  defp kept_attribute?(key) when is_atom(key),
    do: MapSet.member?(@kept_attributes, Atom.to_string(key))

  defp kept_attribute?(_key), do: false

  # Every string leaf is hashed; a map that looks like a message keeps its role.
  defp walk(text, ctx) when is_binary(text), do: hash(text, ctx)
  defp walk(list, ctx) when is_list(list), do: Enum.map(list, &walk(&1, ctx))

  defp walk(number, %{numbers?: true} = ctx) when is_number(number),
    do: hash(number_text(number), ctx)

  defp walk(%Decimal{} = decimal, %{numbers?: true} = ctx),
    do: hash(Decimal.to_string(decimal, :normal), ctx)

  defp walk(%module{} = value, %{dates?: true} = ctx) when module in @time_structs,
    do: hash(module.to_iso8601(value), ctx)

  defp walk(%module{} = value, _ctx) when module in @kept_structs, do: value

  # Any other struct could carry text, so it becomes a plain map, hashed like one that is
  # not a message (its fields are never read as a role).
  defp walk(%_{} = struct, ctx), do: struct |> Map.from_struct() |> walk_values(ctx)

  defp walk(map, ctx) when is_map(map) do
    if Enum.any?(@message_keys, &Map.has_key?(map, &1)) do
      hash_message(map, ctx)
    else
      walk_values(map, ctx)
    end
  end

  defp walk(value, _ctx), do: value

  # A map that is not a message: its keys can be content too (`%{"Jane Doe" => ...}`), so a
  # string key is hashed, and a number key when numbers are. Atom keys come from code.
  defp walk_values(map, ctx),
    do: Map.new(map, fn {key, value} -> {walk_key(key, ctx), walk(value, ctx)} end)

  defp walk_key(key, ctx) when is_binary(key), do: hash(key, ctx)
  defp walk_key(key, %{numbers?: true} = ctx) when is_number(key), do: hash(number_text(key), ctx)
  defp walk_key(key, _ctx), do: key

  defp hash_message(message, ctx) do
    Map.new(message, fn
      {key, role} when key in ["role", :role] -> {key, keep_role(role, ctx)}
      {key, value} when key in ["content", :content] -> {key, hash_content(value, ctx)}
      {key, parts} when key in ["parts", :parts] -> {key, hash_parts(parts, ctx)}
      {key, value} -> {key, walk(value, ctx)}
    end)
  end

  defp keep_role(role, _ctx) when role in @known_roles, do: role
  defp keep_role(role, ctx), do: walk(role, ctx)

  defp hash_content(parts, ctx) when is_list(parts) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) -> keep_type(part, ctx, &walk(&1, ctx))
      other -> walk(other, ctx)
    end)
  end

  defp hash_content(value, ctx), do: walk(value, ctx)

  defp hash_parts(parts, ctx) when is_list(parts) do
    Enum.map(parts, fn
      %{} = part when not is_struct(part) -> keep_type(part, ctx, &hash(encode(&1), ctx))
      other -> walk(other, ctx)
    end)
  end

  defp hash_parts(value, ctx), do: walk(value, ctx)

  defp keep_type(part, ctx, fun) do
    Map.new(part, fn
      {key, type} when key in ["type", :type] -> {key, keep_type_name(type, ctx)}
      {key, value} -> {key, fun.(value)}
    end)
  end

  defp keep_type_name(type, ctx) when is_binary(type) do
    if Regex.match?(@type_name, type), do: type, else: hash(type, ctx)
  end

  defp keep_type_name(type, ctx), do: walk(type, ctx)

  defp number_text(integer) when is_integer(integer), do: Integer.to_string(integer)
  defp number_text(float) when is_float(float), do: :erlang.float_to_binary(float, [:short])

  defp encode(text) when is_binary(text), do: text

  # A value Jason cannot encode is still hashed, never stored in clear.
  defp encode(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  defp hash(text, %{salt: nil}), do: "sha256:" <> hex(:crypto.hash(:sha256, text))
  defp hash(text, %{salt: salt}), do: "sha256:" <> hex(:crypto.mac(:hmac, :sha256, salt, text))

  defp hex(digest), do: Base.encode16(digest, case: :lower)
end
