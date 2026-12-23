defmodule Cupel.MCP.Tools do
  @moduledoc false

  # The MCP tools, as data: name, description, inputSchema (JSON Schema with
  # additionalProperties false), the {module, function} handler and the list a too-large
  # result is cut by. `tools/1` builds the list from the mount's options, so a later story
  # adds its tools by mount type. The trace tools read through the instance's
  # dashboard_store (Cupel.Store by default, as the dashboard does) with the viewer's scopes
  # and the instance's dashboard_query_timeout; the only tool that writes is
  # add_span_to_dataset (Cupel.MCP.Tools.Evals).

  alias Cupel.InternalError
  alias Cupel.MCP.Tools.Dev
  alias Cupel.MCP.Tools.Evals
  alias Cupel.MCP.Tools.Guide
  alias Cupel.Redactor.HashContent
  alias Cupel.Store
  alias Cupel.Web.Load

  @not_visible "No trace with that id is visible to you."
  @omitted "omitted: mcp_include_content is false"
  # search_traces counts at most this many traces (hardening #11 item 20).
  @count_cap 10_000
  # usage_summary's group_by argument and what Store.usage/1 takes for it.
  @group_by Map.merge(
              %{"model" => :model, "name" => :name, "scope" => :scope},
              Map.new(HashContent.groupable_attributes(), &{"attribute:" <> &1, {:attribute, &1}})
            )
  @since %{"1h" => 3_600, "24h" => 86_400, "7d" => 604_800, "30d" => 2_592_000}

  @type tool :: %{
          name: String.t(),
          description: String.t(),
          inputSchema: map(),
          handler: {module(), atom()},
          list_key: atom() | nil
        }

  @typedoc "The viewer's request: config, scopes, the clock, and the mount (added by call/4)."
  @type context :: %{
          required(:config) => Cupel.Config.t(),
          required(:scopes) => Store.scopes(),
          required(:now) => DateTime.t(),
          optional(:mount) => map(),
          optional(:can_edit) => boolean()
        }

  @typedoc "A payload is a map encoded as JSON, or `{:text, markdown}` returned as is."
  @type outcome :: {:ok, map() | {:text, String.t()}, atom() | nil} | {:tool_error, String.t()}

  @dev_only "query_sql and describe_tables exist only on a dev mount."
  @internal "Cupel hit an internal error running this tool. Try again in a moment."

  @doc """
  The tools of a mount with access options `mount`: the trace tools, the eval tools
  (Cupel.MCP.Tools.Evals) and load_guide on every mount, and the SQL tools
  (Cupel.MCP.Tools.Dev) only on a dev mount.
  """
  @spec tools(map()) :: [tool()]
  def tools(mount) do
    dev = if dev_mount?(mount), do: Dev.tools(), else: []
    trace_tools() ++ Evals.tools() ++ Guide.tools(mount) ++ dev
  end

  @doc """
  True when the mount lets every viewer in through `allow_dev: true` in `:dev` with no
  resolver (Cupel.Web.Auth's dev rule): every viewer there already sees every scope, so
  raw SQL bypasses nothing. A mount compiled in any other env is never a dev mount.
  """
  @spec dev_mount?(map()) :: boolean()
  def dev_mount?(%{resolver: nil, allow_dev: true, env: :dev}), do: true
  def dev_mount?(_mount), do: false

  defp trace_tools do
    [
      %{
        name: "search_traces",
        description:
          "Find traces, newest first. Each trace has its models, status, total tokens, " <>
            "cost (a decimal string) and latency. Page with limit and offset. total counts " <>
            "at most 10,000 traces; total_capped is true when more match.",
        inputSchema:
          object(%{
            "since" => since_schema(),
            "scope" => %{type: "string", description: "Only traces whose root has this scope."},
            "model" => %{type: "string", description: "Only traces with a call to this model."},
            "status" => %{type: "string", enum: ["ok", "error"]},
            "name_contains" => %{type: "string", description: "Root name contains this text."},
            "limit" => %{type: "integer", minimum: 1, maximum: 50, default: 20},
            "offset" => %{type: "integer", minimum: 0, default: 0}
          }),
        handler: {__MODULE__, :search_traces},
        list_key: :traces
      },
      %{
        name: "get_trace",
        description:
          "The spans of one trace in start order, without content. With span_id, that one " <>
            "span with its input, output and attributes when the app allows content.",
        inputSchema:
          object(
            %{
              "trace_id" => %{type: "string"},
              "span_id" => %{type: "string"}
            },
            ["trace_id"]
          ),
        handler: {__MODULE__, :get_trace},
        list_key: :spans
      },
      %{
        name: "usage_summary",
        description:
          "LLM calls, errors, tokens, cost and p95 latency per model, name, scope or one of " <>
            "the listed attributes (attribute:<key>; null groups the calls without it), " <>
            "highest cost first. input_tokens leaves out the prompt-cache tokens, which " <>
            "have counts of their own. cost leaves out the unpriced_calls: calls with " <>
            "tokens but no price for them.",
        inputSchema:
          object(%{
            "since" => since_schema(),
            "group_by" => %{type: "string", enum: Map.keys(@group_by), default: "model"}
          }),
        handler: {__MODULE__, :usage_summary},
        list_key: :rows
      }
    ]
  end

  @doc "The tool definitions as `tools/list` returns them (no handler)."
  @spec list(map()) :: [map()]
  def list(mount), do: Enum.map(tools(mount), &Map.take(&1, [:name, :description, :inputSchema]))

  @doc """
  Runs tool `name` with `args` for the viewer in `context`. A null argument counts as
  absent. Returns `{:ok, payload, list_key}`, `{:tool_error, text}` for a bad argument, an
  invisible trace, a store error or a fault inside the handler (reported as
  `[:cupel, :internal_error]`), or `:unknown` for a tool that does not exist. Never raises.
  """
  @spec call(map(), String.t(), map(), context()) :: outcome() | :unknown
  def call(mount, name, args, context) do
    case Enum.find(tools(mount), &(&1.name == name)) do
      nil when name in ["query_sql", "describe_tables"] ->
        {:tool_error, @dev_only}

      nil ->
        :unknown

      %{handler: {module, fun}} = tool ->
        with {:ok, args} <- validate(drop_nulls(args), tool.inputSchema),
             {:ok, payload} <- run(module, fun, args, Map.put(context, :mount, mount)) do
          {:ok, payload, tool.list_key}
        end
    end
  end

  @doc "The text a viewer reads when a tool fails inside Cupel (a handler or its encoding)."
  @spec internal_error_message() :: String.t()
  def internal_error_message, do: @internal

  # A raise, throw or exit in a handler is Cupel's own fault: the viewer gets a generic
  # tool error and the host gets [:cupel, :internal_error] with the reason (AC-1.19.7).
  defp run(module, fun, args, context) do
    InternalError.safely(context.config.name, fun, {:tool_error, @internal}, fn ->
      apply(module, fun, [args, context])
    end)
  end

  ## Handlers

  @doc false
  @spec search_traces(map(), context()) :: {:ok, map()} | {:tool_error, String.t()}
  def search_traces(args, context) do
    opts = store_opts(context)

    filters = [
      from: since(args, context),
      scope: args["scope"],
      model: args["model"],
      status: status(args["status"]),
      name: args["name_contains"]
    ]

    page = [limit: args["limit"], offset: args["offset"]]

    store = context.config.dashboard_store

    with {:ok, roots} <- store.list_traces(opts ++ filters ++ page),
         {:ok, count} <- store.count_traces_capped(opts ++ filters ++ [cap: @count_cap]),
         {:ok, totals} <- store.trace_totals(Enum.map(roots, & &1.trace_id), opts) do
      {:ok,
       %{
         traces: Enum.map(roots, &trace_row(&1, Map.get(totals, &1.trace_id))),
         total: min(count, @count_cap),
         total_capped: count > @count_cap
       }}
    else
      error -> store_error(error, :range)
    end
  end

  @doc false
  @spec get_trace(map(), context()) :: {:ok, map()} | {:tool_error, String.t()}
  # The span list reads no input, output or attributes and each error only cut to 1,000
  # characters (content: :errors), and one span is read whole on its own with
  # get_span/3 (hardening #11 item 18), so a call never loads up to 2,000 spans' input,
  # output and attributes, and a span past the list's cap can still be read.
  def get_trace(%{"trace_id" => trace_id} = args, context) do
    store = context.config.dashboard_store
    content? = context.config.mcp_include_content

    result =
      case args["span_id"] do
        nil -> store.get_trace(trace_id, store_opts(context) ++ [content: :errors])
        span_id -> store.get_span(trace_id, span_id, store_opts(context))
      end

    case result do
      {:ok, %{spans: spans, truncated: truncated}} ->
        {:ok, %{spans: Enum.map(spans, &span_row(&1, content?)), truncated: truncated}}

      {:ok, %Cupel.Span{} = span} ->
        {:ok, %{span: Map.merge(span_row(span, content?), content(span, content?))}}

      {:error, :not_found} ->
        {:tool_error, @not_visible}

      error ->
        store_error(error, :no_range)
    end
  end

  defp content(span, true),
    do: %{input: span.input, output: span.output, attributes: span.attributes}

  defp content(_span, false), do: %{input: @omitted, output: @omitted, attributes: @omitted}

  @doc false
  @spec usage_summary(map(), context()) :: {:ok, map()} | {:tool_error, String.t()}
  def usage_summary(args, context) do
    group_by = args["group_by"]

    opts =
      store_opts(context) ++
        [from: since(args, context), group_by: Map.fetch!(@group_by, group_by)]

    case context.config.dashboard_store.usage(opts) do
      {:ok, rows} -> {:ok, %{group_by: group_by, rows: Enum.map(rows, &usage_row/1)}}
      error -> store_error(error, :range)
    end
  end

  ## Rows

  defp trace_row(root, totals) do
    totals =
      totals ||
        %{
          models: [],
          total_tokens: 0,
          cost: nil,
          unpriced_calls: 0,
          error?: root.status == :error
        }

    %{
      trace_id: root.trace_id,
      name: root.name,
      models: totals.models,
      status: if(totals.error?, do: "error", else: "ok"),
      total_tokens: totals.total_tokens,
      cost: decimal(totals.cost),
      unpriced_calls: totals.unpriced_calls,
      latency_ms: ms(root.duration_us),
      started_at: DateTime.to_iso8601(root.started_at)
    }
  end

  # The error text can quote the content, and only Mask and HashContent redact it,
  # so without mcp_include_content a non-nil error is the omitted marker.
  defp span_row(span, content?) do
    %{
      span_id: span.span_id,
      parent_span_id: span.parent_span_id,
      name: span.name,
      kind: span.kind,
      model: span.model,
      status: span.status,
      error: span.error && if(content?, do: span.error, else: @omitted),
      input_tokens: span.input_tokens,
      output_tokens: span.output_tokens,
      cache_read_tokens: span.cache_read_tokens,
      cache_write_tokens: span.cache_write_tokens,
      cost: decimal(span.cost),
      duration_ms: ms(span.duration_us)
    }
  end

  defp usage_row(row) do
    %{
      group: row.group,
      calls: row.calls,
      errors: row.errors,
      input_tokens: row.input_tokens,
      output_tokens: row.output_tokens,
      cache_read_tokens: row.cache_read_tokens,
      cache_write_tokens: row.cache_write_tokens,
      cost: decimal(row.cost),
      unpriced_calls: row.unpriced_calls,
      p95_ms: row.p95_ms && Float.round(row.p95_ms, 1)
    }
  end

  defp decimal(nil), do: nil
  # The column's scale pads with zeros ("0.0500000000"); normalized it reads "0.05".
  defp decimal(%Decimal{} = d), do: d |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp ms(nil), do: nil
  defp ms(us), do: Float.round(us / 1000, 1)

  ## Arguments

  @doc false
  # An object schema with additionalProperties false; the tool modules build theirs here.
  @spec object(map(), [String.t()]) :: map()
  def object(properties, required \\ []) do
    schema = %{type: "object", properties: properties, additionalProperties: false}
    if required == [], do: schema, else: Map.put(schema, :required, required)
  end

  defp since_schema,
    do: %{type: "string", enum: Map.keys(@since) |> Enum.sort(), default: "24h"}

  defp since(args, context), do: DateTime.add(context.now, -Map.fetch!(@since, args["since"]))

  defp status("ok"), do: :ok
  defp status("error"), do: :error
  defp status(nil), do: nil

  # Checks `args` against `schema` and fills the defaults. The error names the argument.
  defp validate(args, schema) when is_map(args) do
    properties = schema.properties

    with :ok <- known(args, properties),
         :ok <- required(args, Map.get(schema, :required, [])) do
      Enum.reduce_while(properties, {:ok, args}, &check_property/2)
    end
  end

  defp validate(nil, schema), do: validate(%{}, schema)
  defp validate(_args, _schema), do: {:tool_error, "Invalid arguments: must be an object."}

  # A JSON null is an absent argument: its default applies, and a required one is missing.
  defp drop_nulls(args) when is_map(args),
    do: Map.reject(args, fn {_key, value} -> is_nil(value) end)

  defp drop_nulls(args), do: args

  defp check_property({key, spec}, {:ok, args}) do
    case check(Map.get(args, key), spec) do
      :ok -> {:cont, {:ok, put_default(args, key, spec)}}
      {:error, expected} -> {:halt, {:tool_error, "Invalid argument #{key}: #{expected}."}}
    end
  end

  defp known(args, properties) do
    case Enum.find(Map.keys(args), &(not Map.has_key?(properties, &1))) do
      nil -> :ok
      key -> {:tool_error, "Unknown argument #{key}."}
    end
  end

  defp required(args, required) do
    case Enum.find(required, &(not Map.has_key?(args, &1))) do
      nil -> :ok
      key -> {:tool_error, "Missing argument #{key}."}
    end
  end

  defp put_default(args, key, %{default: default}), do: Map.put_new(args, key, default)
  defp put_default(args, _key, _spec), do: args

  defp check(nil, _spec), do: :ok

  defp check(value, %{type: "string", enum: values}) do
    if value in values, do: :ok, else: {:error, "must be one of #{Enum.join(values, ", ")}"}
  end

  defp check(value, %{type: "boolean"}) when is_boolean(value), do: :ok
  defp check(_value, %{type: "boolean"}), do: {:error, "must be a boolean"}

  defp check(value, %{type: "string"}) when is_binary(value), do: :ok
  defp check(_value, %{type: "string"}), do: {:error, "must be a string"}

  defp check(value, %{type: "integer"} = spec) when is_integer(value) do
    min = Map.get(spec, :minimum)
    max = Map.get(spec, :maximum)

    if (min == nil or value >= min) and (max == nil or value <= max),
      do: :ok,
      else: {:error, "must be an integer #{range(min, max)}"}
  end

  defp check(_value, %{type: "integer"} = spec),
    do: {:error, "must be an integer #{range(spec[:minimum], spec[:maximum])}"}

  defp range(min, nil), do: "of at least #{min}"
  defp range(min, max), do: "from #{min} to #{max}"

  ## Store

  defp store_opts(context) do
    [
      config: context.config,
      scopes: context.scopes,
      timeout: context.config.dashboard_query_timeout
    ]
  end

  @doc false
  # A store error as the tool error a viewer reads: the dashboard's flash text.
  @spec store_error(term(), :range | :no_range) :: {:tool_error, String.t()}
  def store_error({:error, :timeout}, :range), do: {:tool_error, Load.timeout_message()}

  def store_error({:error, :timeout}, :no_range),
    do: {:tool_error, Load.timeout_no_range_message()}

  def store_error(_error, _kind), do: {:tool_error, Load.unavailable_message()}
end
