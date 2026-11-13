if Code.ensure_loaded?(:otel_exporter) do
  defmodule Cupel.OpenTelemetry.Exporter do
    @moduledoc """
    An OpenTelemetry traces exporter that stores the spans your LLM libraries already emit
    (ReqLLM, LangChain, agent_obs, any GenAI or OpenInference instrumentation) as Cupel
    spans. It is compiled only when the host depends on `:opentelemetry`.

        config :opentelemetry,
          traces_exporter: {Cupel.OpenTelemetry.Exporter, %{scope_attribute: "tenant.id"}}

    ## Options (the exporter config map)

      * `:scope_attribute` - the span attribute whose value becomes the Cupel `scope`.
        Default `"cupel.scope"`. A span without it has scope `nil`; the store shows an
        untagged span under its trace root's scope, so tagging only the root is enough.
      * `:instance` - the name of the Cupel instance whose writer receives the spans.
        Default `Cupel`.
      * `:sink` - a one-argument function given each span map. Default: hand it to the
        instance's writer (`Cupel.Writer`), which never blocks.

    `export/4` never raises and always returns `:ok`: a record that cannot be mapped or
    sent is skipped and reported as `[:cupel, :internal_error]` (measurements
    `%{count: 1}`, metadata `%{name: instance, function: :export, kind: kind, reason:
    inspected_reason, span_name: name | nil}`). Nothing is logged.

    ## Mapping

    Ids: the integer `trace_id` and `span_id` become 32 and 16 lowercase hex characters.
    A parent that is remote (`parent_span_is_remote`) becomes `nil`, so a trace continued
    from another service still has a root here; its id is kept as
    `attributes["cupel.remote_parent_span_id"]`. `started_at` is the start time in UTC,
    `duration_us` the end time minus the start time, and `status` is `:error` when the
    record's status code is `error`.

    For each field the first attribute present wins:

    | field | attributes, in order |
    |---|---|
    | `kind` | `openinference.span.kind` (`LLM` llm, `TOOL` tool, `AGENT` agent, `CHAIN` chain, `RETRIEVER` retriever, `EMBEDDING` embedding, `RERANKER` / `GUARDRAIL` / `EVALUATOR` / `PROMPT` / `DECISION` other), then `gen_ai.operation.name` (`chat`, `text_completion`, `generate_content` llm; `embeddings` embedding; `execute_tool` tool; `invoke_agent`, `create_agent` agent; `retrieval` retriever; `invoke_workflow` chain), else `other` |
    | `model` | `gen_ai.request.model`, `gen_ai.response.model`, `llm.model_name` |
    | `provider` | `gen_ai.provider.name`, `gen_ai.system` (deprecated), `llm.provider`, `llm.system` |
    | `input_tokens` | `gen_ai.usage.input_tokens`, `gen_ai.usage.prompt_tokens` (deprecated), `llm.token_count.prompt` |
    | `output_tokens` | `gen_ai.usage.output_tokens`, `gen_ai.usage.completion_tokens` (deprecated), `llm.token_count.completion` |
    | `input` | `gen_ai.input.messages`, `gen_ai.tool.call.arguments`, `input.value` |
    | `output` | `gen_ai.output.messages`, `gen_ai.tool.call.result`, `output.value` |
    | `name` | for a tool span `gen_ai.tool.name`, `tool.name`; else the span's name |
    | `error` | the status message, else `error.type` |

    A JSON string in `input` or `output` is decoded; any other value is stored as given. A
    token count given as an integer string is parsed. Every attribute the table does not
    consume (including the flattened `llm.input_messages.N.*` keys, `llm.token_count.total`
    and `llm.cost.*`) stays in `attributes` under its original key; consumed keys, deprecated
    aliases included, do not. Cupel computes its own cost.

    Sources, read 2026-11-12:

      * GenAI inference spans: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/client-inference.md
      * execute_tool spans: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/execute-tool.md
      * operation names: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/gen-ai-spans.md
      * deprecations: https://opentelemetry.io/docs/specs/semconv/registry/attributes/gen-ai/
      * OpenInference: https://github.com/Arize-ai/openinference/blob/main/spec/semantic_conventions.md
    """

    @behaviour :otel_exporter

    require Record

    alias Cupel.Config
    alias Cupel.Writer

    Record.defrecordp(
      :span,
      Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    )

    Record.defrecordp(
      :status,
      Record.extract(:status, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
    )

    @typedoc "The exporter's state, built by `init/1`."
    @type state :: %{
            scope_attribute: String.t(),
            instance: atom(),
            sink: (Cupel.span_map() -> term())
          }

    @openinference_kinds %{
      "LLM" => :llm,
      "TOOL" => :tool,
      "AGENT" => :agent,
      "CHAIN" => :chain,
      "RETRIEVER" => :retriever,
      "EMBEDDING" => :embedding,
      "RERANKER" => :other,
      "GUARDRAIL" => :other,
      "EVALUATOR" => :other,
      "PROMPT" => :other,
      "DECISION" => :other
    }

    @operation_kinds %{
      "chat" => :llm,
      "text_completion" => :llm,
      "generate_content" => :llm,
      "embeddings" => :embedding,
      "execute_tool" => :tool,
      "invoke_agent" => :agent,
      "create_agent" => :agent,
      "retrieval" => :retriever,
      "invoke_workflow" => :chain
    }

    @kind_keys ["openinference.span.kind", "gen_ai.operation.name"]
    @model_keys ["gen_ai.request.model", "gen_ai.response.model", "llm.model_name"]
    @provider_keys ["gen_ai.provider.name", "gen_ai.system", "llm.provider", "llm.system"]
    @input_token_keys [
      "gen_ai.usage.input_tokens",
      "gen_ai.usage.prompt_tokens",
      "llm.token_count.prompt"
    ]
    @output_token_keys [
      "gen_ai.usage.output_tokens",
      "gen_ai.usage.completion_tokens",
      "llm.token_count.completion"
    ]
    @input_keys ["gen_ai.input.messages", "gen_ai.tool.call.arguments", "input.value"]
    @output_keys ["gen_ai.output.messages", "gen_ai.tool.call.result", "output.value"]
    @tool_name_keys ["gen_ai.tool.name", "tool.name"]
    @error_type_key "error.type"

    @always_consumed @kind_keys ++
                       @model_keys ++
                       @provider_keys ++
                       @input_token_keys ++
                       @output_token_keys ++ @input_keys ++ @output_keys

    @remote_parent_key "cupel.remote_parent_span_id"

    @doc """
    Builds the exporter state from the config map (see Options). Unknown keys are ignored.
    """
    @impl :otel_exporter
    @spec init(map() | keyword()) :: {:ok, state()}
    def init(config) do
      config = Map.new(config)
      instance = Map.get(config, :instance, Cupel)

      {:ok,
       %{
         scope_attribute: to_string(Map.get(config, :scope_attribute, "cupel.scope")),
         instance: instance,
         sink: Map.get(config, :sink, default_sink(instance))
       }}
    end

    @doc """
    Maps every span record in `tab` and hands each span map to the sink. Logs and metrics
    are ignored. Always returns `:ok`.
    """
    @impl :otel_exporter
    @spec export(:traces | :logs | :metrics, :ets.tab(), term(), state()) :: :ok
    def export(:traces, tab, _resource, state) do
      :ets.foldl(fn record, :ok -> export_record(record, state) end, :ok, tab)
    rescue
      exception -> report(state, :error, exception, nil)
    catch
      kind, reason -> report(state, kind, reason, nil)
    end

    def export(_other, _tab, _resource, _state), do: :ok

    @doc """
    The traces entry point the SDK's span processors call. opentelemetry 1.7.0's
    `otel_batch_processor` and `otel_simple_processor` export through
    `otel_exporter_traces:export/3`, which calls `Module:export(Tab, Resource, Config)`,
    not the 4-arity `:otel_exporter` callback. Same as `export(:traces, tab, resource, state)`.
    """
    @spec export(:ets.tab(), term(), state()) :: :ok
    def export(tab, resource, state), do: export(:traces, tab, resource, state)

    @doc "Nothing to release; returns `:ok`."
    @impl :otel_exporter
    @spec shutdown(state()) :: :ok
    def shutdown(_state), do: :ok

    @doc false
    # The pure mapping of one span record, exposed for tests and the docs' examples.
    @spec to_span_map(tuple(), String.t()) :: Cupel.span_map()
    def to_span_map(record, scope_attribute) do
      attrs = attributes(span(record, :attributes))
      kind = kind(attrs)
      {parent, remote} = parent(record)
      {error, error_consumed} = error(record, attrs)
      {name, name_consumed} = name(record, kind, attrs)

      consumed =
        [scope_attribute | @always_consumed] ++ error_consumed ++ name_consumed

      rest = Map.drop(attrs, consumed)
      rest = if remote, do: Map.put(rest, @remote_parent_key, remote), else: rest

      %{
        trace_id: hex(span(record, :trace_id), 32),
        span_id: hex(span(record, :span_id), 16),
        parent_span_id: parent,
        scope: scope(attrs, scope_attribute),
        kind: kind,
        name: name,
        model: first(attrs, @model_keys),
        provider: first(attrs, @provider_keys),
        input: attrs |> first(@input_keys) |> decode(),
        output: attrs |> first(@output_keys) |> decode(),
        input_tokens: attrs |> first(@input_token_keys) |> tokens(),
        output_tokens: attrs |> first(@output_token_keys) |> tokens(),
        cost: nil,
        status: if(error_status?(record), do: :error, else: :ok),
        error: error,
        started_at: started_at(span(record, :start_time)),
        duration_us: duration_us(span(record, :start_time), span(record, :end_time)),
        attributes: rest
      }
    end

    ## Export

    defp export_record(record, state) do
      state.sink.(to_span_map(record, state.scope_attribute))
      :ok
    rescue
      exception -> report(state, :error, exception, record_name(record))
    catch
      kind, reason -> report(state, kind, reason, record_name(record))
    end

    defp report(state, kind, reason, span_name) do
      :telemetry.execute([:cupel, :internal_error], %{count: 1}, %{
        name: state.instance,
        function: :export,
        kind: kind,
        reason: inspect(reason),
        span_name: span_name
      })

      :ok
    end

    defp record_name(record) do
      case span(record, :name) do
        nil -> nil
        name -> to_string(name)
      end
    rescue
      _ -> nil
    end

    defp default_sink(instance) do
      # Module.concat(instance, "Writer"), the name Cupel.WorkTree registers; the alias
      # Writer here would expand to Cupel.Writer.
      server = Module.concat(instance, "Writer")

      fn span_map ->
        Writer.enqueue(span_map, [instance: instance, server: server] ++ max_queue(instance))
      end
    end

    # The instance's writer_buffer_size bounds the writer's mailbox too; an instance never
    # started leaves enqueue's default, and the span drops as :not_running anyway.
    defp max_queue(instance) do
      case Config.fetch(instance) do
        {:ok, %Config{writer_buffer_size: size}} -> [max_queue: size]
        :error -> []
      end
    end

    ## Mapping

    defp attributes(:undefined), do: %{}
    defp attributes(nil), do: %{}

    defp attributes(attrs) do
      attrs
      |> :otel_attributes.map()
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
    end

    defp hex(:undefined, _width), do: nil
    defp hex(nil, _width), do: nil

    defp hex(id, width) when is_integer(id) do
      id
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(width, "0")
    end

    defp parent(record) do
      case {span(record, :parent_span_id), span(record, :parent_span_is_remote)} do
        {id, _} when id in [:undefined, nil] -> {nil, nil}
        {id, true} -> {nil, hex(id, 16)}
        {id, _} -> {hex(id, 16), nil}
      end
    end

    defp kind(attrs) do
      Map.get(@openinference_kinds, attrs["openinference.span.kind"]) ||
        Map.get(@operation_kinds, attrs["gen_ai.operation.name"]) || :other
    end

    defp name(record, :tool, attrs) do
      case first(attrs, @tool_name_keys) do
        nil -> {to_string(span(record, :name)), @tool_name_keys}
        tool -> {to_string(tool), @tool_name_keys}
      end
    end

    defp name(record, _kind, _attrs), do: {to_string(span(record, :name)), []}

    defp error_status?(record) do
      case span(record, :status) do
        status(code: :error) -> true
        _ -> false
      end
    end

    defp error(record, attrs) do
      if error_status?(record) do
        status(message: message) = span(record, :status)

        case message do
          message when is_binary(message) and message != "" -> {message, [@error_type_key]}
          _ -> {stringify(attrs[@error_type_key]), [@error_type_key]}
        end
      else
        {nil, []}
      end
    end

    defp scope(attrs, key) do
      case Map.fetch(attrs, key) do
        {:ok, value} when not is_nil(value) -> to_string(value)
        _ -> nil
      end
    end

    defp first(attrs, keys) do
      Enum.find_value(keys, fn key ->
        case Map.fetch(attrs, key) do
          {:ok, value} when not is_nil(value) -> value
          _ -> nil
        end
      end)
    end

    defp decode(value) when is_binary(value) do
      case Jason.decode(value) do
        {:ok, decoded} -> decoded
        {:error, _} -> value
      end
    end

    defp decode(value), do: value

    defp tokens(nil), do: nil
    defp tokens(count) when is_integer(count) and count >= 0, do: count

    defp tokens(count) when is_float(count) and count >= 0 and trunc(count) == count,
      do: trunc(count)

    defp tokens(count) when is_binary(count) do
      case Integer.parse(String.trim(count)) do
        {n, ""} when n >= 0 -> n
        _ -> raise ArgumentError, "token count is not an integer: #{inspect(count)}"
      end
    end

    defp tokens(count),
      do: raise(ArgumentError, "token count is not an integer: #{inspect(count)}")

    defp stringify(nil), do: nil
    defp stringify(value) when is_binary(value), do: value
    defp stringify(value) when is_atom(value), do: Atom.to_string(value)
    defp stringify(value), do: inspect(value)

    defp started_at(start) do
      start
      |> :opentelemetry.convert_timestamp(:microsecond)
      |> DateTime.from_unix!(:microsecond)
    end

    defp duration_us(_start, end_time) when end_time in [:undefined, nil], do: nil

    defp duration_us(start, end_time),
      do: max(System.convert_time_unit(end_time - start, :native, :microsecond), 0)
  end
end
