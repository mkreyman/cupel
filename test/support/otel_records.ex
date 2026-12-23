if Code.ensure_loaded?(:otel_exporter) do
  defmodule Cupel.Test.OtelRecords do
    @moduledoc false
    # OpenTelemetry span records, built the way the SDK's batch processor stores them, so the
    # exporter's tests call export/4 directly without starting :opentelemetry (global state).
    # Compiled only with the optional deps, like the exporter itself.

    require Record

    Record.defrecord(
      :span,
      Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    )

    Record.defrecord(
      :status,
      Record.extract(:status, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
    )

    @doc """
    A finished span record. `opts`: `:trace_id`, `:span_id`, `:parent_span_id`,
    `:parent_span_is_remote`, `:name`, `:attributes` (a map), `:status` (`:ok` or
    `{:error, message}`), `:start_time` and `:duration_us`.
    """
    @spec record(keyword()) :: tuple()
    def record(opts \\ []) do
      start = Keyword.get(opts, :start_time, :erlang.monotonic_time())

      duration =
        System.convert_time_unit(Keyword.get(opts, :duration_us, 1_500), :microsecond, :native)

      span(
        trace_id: Keyword.get(opts, :trace_id, random_id(128)),
        span_id: Keyword.get(opts, :span_id, random_id(64)),
        parent_span_id: Keyword.get(opts, :parent_span_id, :undefined),
        parent_span_is_remote: Keyword.get(opts, :parent_span_is_remote, false),
        name: Keyword.get(opts, :name, "span"),
        kind: :internal,
        start_time: start,
        end_time: start + duration,
        attributes: :otel_attributes.new(Keyword.get(opts, :attributes, %{}), 128, :infinity),
        events: [],
        links: [],
        instrumentation_scope: Keyword.get(opts, :instrumentation_scope, :undefined),
        status: status_record(Keyword.get(opts, :status, :unset)),
        is_recording: false
      )
    end

    @doc "A public ETS table keyed like the SDK's, holding `records`."
    @spec table([tuple()]) :: :ets.tid()
    def table(records) do
      tab = :ets.new(:cupel_test_spans, [:set, :public, {:keypos, span(:span_id) + 1}])
      true = :ets.insert(tab, records)
      tab
    end

    defp status_record(:unset), do: :undefined
    defp status_record(:ok), do: status(code: :ok, message: "")
    defp status_record({:error, message}), do: status(code: :error, message: message)

    defp random_id(bits) do
      <<id::size(^bits)>> = :crypto.strong_rand_bytes(div(bits, 8))
      id
    end
  end
end
