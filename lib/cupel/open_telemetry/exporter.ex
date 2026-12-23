if Code.ensure_loaded?(:otel_exporter) do
  defmodule Cupel.OpenTelemetry.Exporter do
    @moduledoc """
    An OpenTelemetry traces exporter that stores the spans your LLM libraries already emit
    (ReqLLM, LangChain, agent_obs, any GenAI or OpenInference instrumentation) as Cupel
    spans. It is compiled only when the host depends on `:opentelemetry`.

    Run it as an additional span processor, so the host's own exporter keeps receiving
    every span (`traces_exporter:` would replace it). The SDK gives each processor in the
    list a name of its own:

        config :opentelemetry,
          processors: [
            {:otel_batch_processor, %{exporter: {:opentelemetry_exporter, %{}}}},
            {:otel_batch_processor,
             %{exporter: {Cupel.OpenTelemetry.Exporter, %{scope_attribute: "tenant.id"}}}}
          ]

    A host that exports nowhere else may use
    `traces_exporter: {Cupel.OpenTelemetry.Exporter, %{...}}` instead.

    ## Options (the exporter config map)

      * `:scope_attribute` - the span attribute whose value becomes the Cupel `scope`.
        Default `"cupel.scope"`. A span without it has scope `nil`; the store shows an
        untagged span under its trace root's scope, so tagging only the root Cupel stores is
        enough (see Which spans are stored for which root that is).
      * `:instance` - the name of the Cupel instance whose writer receives the spans.
        Default `Cupel`.
      * `:sink` - a one-argument function given each span map. Default: hand it to the
        instance's writer, which never blocks.
      * `:keep_all` - `true` stores every span record (see below). Default `false`.

    ## Which spans are stored

    By default only LLM spans are stored: a record with an `openinference.span.kind`
    attribute or any `gen_ai.*` attribute, together with its ancestors exported in the same
    batch, so an LLM call keeps the request span it ran under as its trace root. A host's
    HTTP, SQL and other spans without an LLM span below them are skipped, so they never fill
    `cupel_spans` or push LLM spans out of the writer's buffer.

    A parent ends after its children, so it is often exported in a later batch. A stored
    span whose parent is not in its batch is stored as a root (`parent_span_id` `nil`), with
    the parent's id kept as `attributes["cupel.parent_span_id"]`, so its trace is listed
    whatever batch the parent ends in. When that parent is itself an LLM span (an agent
    that ends after its calls), it is stored in its own batch and the trace shows more than
    one root in the list; its page still holds every span. The scope tag must therefore be
    on the spans Cupel stores: a tag only on the host's request span, which is not stored,
    leaves them with scope `nil`, seen only by a viewer of every scope. `keep_all: true`
    stores every parent and keeps every link.

    A parent in the batch that cannot be mapped (see below) is not stored, so its children
    are stored as roots too, with or without `keep_all`. A parent the writer drops after the
    sink took it (`:too_large`, `:redactor_error`, `:overloaded`, `:buffer_full`) is not
    known here: its children keep its id as `parent_span_id`, are not roots, and their trace
    is not listed.

    With `keep_all: true` every record is stored except queries on Cupel's own tables (a
    record whose name contains `:cupel_` or whose `db.sql.table`, `db.collection.name` or
    `source` attribute starts with `cupel_`, as `opentelemetry_ecto` tags them), so Cupel's
    writes never feed back into Cupel. Cupel passes `telemetry_options: [cupel: true]` on
    its own repo calls for a host's handlers that read Ecto telemetry options.

    ## Trace ids come from the caller

    The SDK continues a trace from an incoming `traceparent` header, so on a public endpoint
    the client chooses the trace id: requests that send one id are stored as roots of one
    trace. Cupel keeps the remote parent's id as `attributes["cupel.remote_parent_span_id"]`
    and cannot replace the trace id here, because the child spans of that request carry it
    too and may arrive in later batches. A public endpoint should not extract `traceparent`
    from untrusted requests (configure its propagator or its instrumentation not to), or
    should start a new trace for each request.

    `export/4` never raises and always returns `:ok`: a record that cannot be mapped or
    sent is skipped and reported as `[:cupel, :internal_error]` (measurements
    `%{count: 1}`, metadata `%{name: instance, function: :export, kind: kind, reason:
    shape, span_name: name | nil}`, the reason's shape such as `"ArgumentError"`, never the
    record's values). Nothing is logged.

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
    | `cache_read_tokens` | `gen_ai.usage.cache_read.input_tokens`, `llm.token_count.prompt_details.cache_read` |
    | `cache_write_tokens` | `gen_ai.usage.cache_write.input_tokens`, `gen_ai.usage.cache_creation.input_tokens` (earlier name), `llm.token_count.prompt_details.cache_write` |
    | `input` | `gen_ai.input.messages`, `gen_ai.tool.call.arguments`, `input.value` |
    | `output` | `gen_ai.output.messages`, `gen_ai.tool.call.result`, `output.value` |
    | `name` | for a tool span `gen_ai.tool.name`, `tool.name`; else the span's name |
    | `error` | the status message, else `error.type` |

    A string in `input` or `output` that is a JSON object or array is decoded; any other
    value, a string holding a JSON number or `true` included, is stored as given, so text
    stays text for the redactors. A token count given as an integer string is parsed.

    Both conventions count cached tokens inside the input tokens, and Cupel's `input_tokens`
    leaves them out (each count has its own price), so the cache counts are subtracted from
    it. Two kinds of span are taken to leave them out already, and their input count is stored
    as given: one with fewer input tokens than cached ones, and one from LangChain
    (instrumentation scope `langchain`) for the provider `anthropic`, because
    `LangChain.OpenTelemetry` (read at 0.18.0) copies Anthropic's own count, which leaves
    cached tokens out. Another instrumentation that does the same is not recognised, and its
    `input_tokens` come out too low.

    ## Content attributes

    An attribute that carries prompt, completion, message, tool-argument, tool-result or
    document text never stays in `attributes`: it moves into `input` or `output`, the two
    fields every redactor (`Cupel.Redactor.HashContent` included) rewrites. A key is a
    content key when it equals one of the keys below, or starts with one of the prefixes
    below followed by `.` (so `llm.input_messages` covers
    `llm.input_messages.0.message.content`):

      * input side, keys: `input.value`, `gen_ai.input.messages`,
        `gen_ai.tool.call.arguments`, `gen_ai.system_instructions`,
        `gen_ai.retrieval.query.text`, `tool.parameters`, `reranker.query`, `embedding.text`,
        `audio.transcript`
      * input side, prefixes: `llm.input_messages`, `llm.prompts`, `llm.prompt_template`,
        `input.documents`, `gen_ai.prompt` (deprecated; `gen_ai.prompt.name`, a prompt's
        name, is not content), `tool_call`, `message`, `message_content`, `document`,
        `reranker.input_documents`, `embedding.embeddings`
      * output side, keys: `output.value`, `gen_ai.output.messages`,
        `gen_ai.tool.call.result`, `llm.function_call`, `gen_ai.evaluation.explanation`,
        `evaluation.explanation`, `annotation.explanation`
      * output side, prefixes: `llm.output_messages`, `llm.choices`, `output.documents`,
        `gen_ai.completion` (deprecated), `retrieval.documents`, `gen_ai.retrieval.documents`,
        `reranker.output_documents`

    The `input` row of the table above picks the main value. When the span carries no other
    input-side content key, `input` is that value alone, as before. When it does, `input` is
    a map: `%{"value" => main, "attributes" => %{key => value}}`, where `"attributes"` holds
    every other input-side content key under its original attribute key (a JSON object or
    array string decoded, as above), and `"value"` is absent when no main key is present.
    `output` is built the same way from the output-side keys. A content key whose value is
    `nil` is dropped. Tool definitions (`llm.tools.*`, `gen_ai.tool.definitions`,
    `gen_ai.tool.description`) are written by the developer, not the user, and stay in
    `attributes`.

    Every other attribute the table does not consume (`llm.token_count.total`,
    `llm.cost.*`, `llm.invocation_parameters`, `http.*`, ...) stays in `attributes` under its
    original key; consumed keys, deprecated aliases included, do not. The one exception is
    `gen_ai.operation.name`, which sets `kind` and stays too, so usage can be grouped by it.
    Cupel computes its own cost.

    Sources, read 2026-11-12:

      * GenAI inference spans: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/client-inference.md
      * execute_tool spans: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/execute-tool.md
      * operation names: https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/gen-ai-spans.md
      * deprecations: https://opentelemetry.io/docs/specs/semconv/registry/attributes/gen-ai/
      * OpenInference: https://github.com/Arize-ai/openinference/blob/main/spec/semantic_conventions.md
    """

    @behaviour :otel_exporter

    require Record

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
            sink: (Cupel.span_map() -> term()),
            keep_all: boolean()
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

    @openinference_kind_key "openinference.span.kind"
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
    @cache_read_keys [
      "gen_ai.usage.cache_read.input_tokens",
      "llm.token_count.prompt_details.cache_read"
    ]
    @cache_write_keys [
      "gen_ai.usage.cache_write.input_tokens",
      "gen_ai.usage.cache_creation.input_tokens",
      "llm.token_count.prompt_details.cache_write"
    ]
    @input_keys ["gen_ai.input.messages", "gen_ai.tool.call.arguments", "input.value"]
    @output_keys ["gen_ai.output.messages", "gen_ai.tool.call.result", "output.value"]
    @tool_name_keys ["gen_ai.tool.name", "tool.name"]
    @error_type_key "error.type"

    # gen_ai.operation.name is not here: it stays in the attributes (see the moduledoc).
    @always_consumed [@openinference_kind_key] ++
                       @model_keys ++
                       @provider_keys ++
                       @input_token_keys ++
                       @output_token_keys ++
                       @cache_read_keys ++
                       @cache_write_keys

    # Content attributes (see the moduledoc): every key that carries prompt, completion,
    # message, tool or document text, and the side whose redactors must see it. A prefix
    # matches the key itself or the key followed by ".". Main keys (@input_keys,
    # @output_keys) are listed here too.
    @input_content_keys @input_keys ++
                          [
                            "gen_ai.system_instructions",
                            "gen_ai.retrieval.query.text",
                            "tool.parameters",
                            "reranker.query",
                            "embedding.text",
                            "audio.transcript"
                          ]
    @input_content_prefixes [
      "llm.input_messages",
      "llm.prompts",
      "llm.prompt_template",
      "input.documents",
      "gen_ai.prompt",
      "tool_call",
      "message",
      "message_content",
      "document",
      "reranker.input_documents",
      "embedding.embeddings"
    ]
    @output_content_keys @output_keys ++
                           [
                             "llm.function_call",
                             "gen_ai.evaluation.explanation",
                             "evaluation.explanation",
                             "annotation.explanation"
                           ]
    @output_content_prefixes [
      "llm.output_messages",
      "llm.choices",
      "output.documents",
      "gen_ai.completion",
      "retrieval.documents",
      "gen_ai.retrieval.documents",
      "reranker.output_documents"
    ]
    # Matched by a content prefix but holding no content.
    @not_content ["gen_ai.prompt.name"]

    @remote_parent_key "cupel.remote_parent_span_id"
    @parent_key "cupel.parent_span_id"

    # Where opentelemetry_ecto puts a query's table (old and current semantic conventions).
    @table_keys ["db.sql.table", "db.collection.name", "source"]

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
         sink: Map.get(config, :sink, default_sink(instance)),
         keep_all: Map.get(config, :keep_all) == true
       }}
    end

    @doc """
    Maps the span records in `tab` that Cupel keeps (see Which spans are stored) and hands
    each span map to the sink. Logs and metrics are ignored. Always returns `:ok`.
    """
    @impl :otel_exporter
    @spec export(:traces | :logs | :metrics, :ets.tab(), term(), state()) :: :ok
    def export(:traces, tab, _resource, state) do
      records = tab |> :ets.tab2list() |> kept(state)
      mapped = Enum.flat_map(records, &map_record(&1, state))
      stored = stored_ids(records, mapped, state)
      Enum.each(mapped, &export_record(&1, stored, state))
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
      cache_read = attrs |> first(@cache_read_keys) |> tokens()
      cache_write = attrs |> first(@cache_write_keys) |> tokens()
      input_tokens = attrs |> first(@input_token_keys) |> tokens()

      consumed =
        [scope_attribute | @always_consumed] ++ error_consumed ++ name_consumed

      {inputs, outputs, rest} = attrs |> Map.drop(consumed) |> split_content()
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
        input: place(inputs, @input_keys),
        output: place(outputs, @output_keys),
        input_tokens:
          if(uncached_input?(record, attrs),
            do: input_tokens,
            else: uncached(input_tokens, (cache_read || 0) + (cache_write || 0))
          ),
        output_tokens: attrs |> first(@output_token_keys) |> tokens(),
        cache_read_tokens: cache_read,
        cache_write_tokens: cache_write,
        cost: nil,
        status: if(error_status?(record), do: :error, else: :ok),
        error: error,
        started_at: started_at(span(record, :start_time)),
        duration_us: duration_us(span(record, :start_time), span(record, :end_time)),
        attributes: rest
      }
    end

    ## Selection

    # By default, the LLM records and their ancestors in the same batch (so a stored record's
    # parent is stored in this batch or not in it at all, see unlink/3); with keep_all,
    # every record but Cupel's own queries. A record that cannot be read here is kept, so
    # export_record/2 reports it as before.
    defp kept(records, %{keep_all: true}), do: Enum.reject(records, &own_query?/1)

    defp kept(records, _state) do
      by_id = Map.new(records, fn record -> {safe_span_id(record), record} end)

      wanted =
        records
        |> Enum.filter(&llm_record?/1)
        |> Enum.reduce(MapSet.new(), &with_ancestors(&1, &2, by_id))

      Enum.filter(records, &MapSet.member?(wanted, safe_span_id(&1)))
    end

    defp with_ancestors(record, wanted, by_id) do
      id = safe_span_id(record)

      if MapSet.member?(wanted, id) do
        wanted
      else
        wanted = MapSet.put(wanted, id)

        case Map.fetch(by_id, safe_parent_id(record)) do
          {:ok, parent} -> with_ancestors(parent, wanted, by_id)
          :error -> wanted
        end
      end
    end

    defp llm_record?(record) do
      Enum.any?(attributes(span(record, :attributes)), fn {key, _value} ->
        key == "openinference.span.kind" or String.starts_with?(key, "gen_ai.")
      end)
    rescue
      _ -> true
    end

    # A query on one of Cupel's tables, as opentelemetry_ecto names and tags it
    # ("<repo prefix>.query:cupel_spans", db.sql.table / db.collection.name / source).
    # Cupel's raw SQL (the pruner's delete, MCP dev queries) has no source and is only
    # dropped by the default selection.
    defp own_query?(record) do
      attrs = attributes(span(record, :attributes))

      String.contains?(to_string(span(record, :name)), ":cupel_") or
        Enum.any?(@table_keys, &(to_string(attrs[&1]) =~ ~r/\Acupel_/))
    rescue
      _ -> false
    end

    defp safe_span_id(record) do
      span(record, :span_id)
    rescue
      _ -> {:unreadable, record}
    end

    defp safe_parent_id(record) do
      span(record, :parent_span_id)
    rescue
      _ -> nil
    end

    # The span ids this batch stores: the records that mapped (hardening #12 review 5), so a
    # parent in the batch that fails to map does not keep its child off the trace list. With
    # keep_all, {:all_but, failed}: a parent missing from the batch is stored when its own
    # batch is exported, and only one of this batch that failed to map is not.
    defp stored_ids(records, mapped, %{keep_all: true}) do
      ok = mapped_ids(mapped)
      {:all_but, records |> MapSet.new(&safe_span_id/1) |> MapSet.difference(ok)}
    end

    defp stored_ids(_records, mapped, _state), do: mapped_ids(mapped)

    defp mapped_ids(mapped), do: MapSet.new(mapped, fn {record, _} -> safe_span_id(record) end)

    ## Export

    # [{record, span_map}], or [] for a record that cannot be mapped, reported.
    defp map_record(record, state) do
      [{record, to_span_map(record, state.scope_attribute)}]
    rescue
      exception -> report_record(state, :error, exception, record)
    catch
      kind, reason -> report_record(state, kind, reason, record)
    end

    defp report_record(state, kind, reason, record) do
      report(state, kind, reason, record_name(record))
      []
    end

    defp export_record({record, span_map}, stored, state) do
      span_map
      |> unlink(record, stored)
      |> state.sink.()

      :ok
    rescue
      exception -> report(state, :error, exception, record_name(record))
    catch
      kind, reason -> report(state, kind, reason, record_name(record))
    end

    # By default a parent that is not in this batch is never stored: it ends later and, the
    # batch holding its LLM descendants already gone, is filtered as a host span. Nor is one
    # in this batch that failed to map. The span is stored as a root, so its trace is listed,
    # and keeps the parent's id as an attribute.
    defp unlink(%{parent_span_id: nil} = span_map, _record, _stored), do: span_map

    defp unlink(span_map, record, {:all_but, failed}) do
      if MapSet.member?(failed, span(record, :parent_span_id)),
        do: as_root(span_map),
        else: span_map
    end

    defp unlink(span_map, record, stored) do
      if MapSet.member?(stored, span(record, :parent_span_id)),
        do: span_map,
        else: as_root(span_map)
    end

    defp as_root(span_map) do
      %{
        span_map
        | parent_span_id: nil,
          attributes: Map.put(span_map.attributes, @parent_key, span_map.parent_span_id)
      }
    end

    defp report(state, kind, reason, span_name) do
      :telemetry.execute([:cupel, :internal_error], %{count: 1}, %{
        name: state.instance,
        function: :export,
        kind: kind,
        reason: Cupel.InternalError.describe(reason),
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

      # enqueue/2 reads the instance's bounds from its configuration, as Cupel's own path
      # does (G12); an instance never started drops the span as :not_running.
      fn span_map -> Writer.enqueue(span_map, instance: instance, server: server) end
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

    # Splits the unconsumed attributes into input-side content, output-side content and the
    # rest. Every content key leaves the rest, whatever its value.
    defp split_content(attrs) do
      Enum.reduce(attrs, {%{}, %{}, %{}}, fn {key, value}, {inputs, outputs, rest} ->
        case content_side(key) do
          :input -> {Map.put(inputs, key, value), outputs, rest}
          :output -> {inputs, Map.put(outputs, key, value), rest}
          nil -> {inputs, outputs, Map.put(rest, key, value)}
        end
      end)
    end

    defp content_side(key) when key in @not_content, do: nil

    defp content_side(key) do
      cond do
        content?(key, @input_content_keys, @input_content_prefixes) -> :input
        content?(key, @output_content_keys, @output_content_prefixes) -> :output
        true -> nil
      end
    end

    defp content?(key, keys, prefixes) do
      key in keys or
        Enum.any?(prefixes, &(key == &1 or String.starts_with?(key, &1 <> ".")))
    end

    # The first main key present is the value; any other content key of the side goes under
    # "attributes" (see the moduledoc). A nil value is dropped.
    defp place(content, main_keys) do
      content = Map.reject(content, fn {_key, value} -> is_nil(value) end)
      main_key = Enum.find(main_keys, &Map.has_key?(content, &1))
      others = Map.delete(content, main_key)

      cond do
        others == %{} and main_key == nil ->
          nil

        others == %{} ->
          decode(content[main_key])

        true ->
          others = Map.new(others, fn {key, value} -> {key, decode(value)} end)
          placed = %{"attributes" => others}
          if main_key, do: Map.put(placed, "value", decode(content[main_key])), else: placed
      end
    end

    # Only a JSON object or array is decoded: a string holding a JSON number or literal
    # stays a string, so a redactor that rewrites text still sees it.
    defp decode(value) when is_binary(value) do
      case Jason.decode(value) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) -> decoded
        _ -> value
      end
    end

    defp decode(value), do: value

    # Both conventions count the cached tokens in the input tokens; Cupel does not.
    # LangChain copies Anthropic's input count, which leaves the cached tokens out.
    defp uncached_input?(record, attrs) do
      case span(record, :instrumentation_scope) do
        {:instrumentation_scope, "langchain", _version, _schema_url} ->
          first(attrs, @provider_keys) == "anthropic"

        _ ->
          false
      end
    end

    defp uncached(input, cached) when is_integer(input) and input >= cached, do: input - cached
    defp uncached(input, _cached), do: input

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
