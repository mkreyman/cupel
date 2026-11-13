if Code.ensure_loaded?(:otel_exporter) do
  defmodule Cupel.OpenTelemetry.ExporterBatchesTest do
    # Hardening #11 item 10, the lead's finding: a parent span ends after its children, so the
    # batch processor often exports it in a later batch. With the default selection, the LLM
    # spans of a batch must still reach the trace list, whatever batch their parent ends in.
    use Cupel.DataCase, async: true

    import Cupel.Test.OtelRecords, only: [record: 1, table: 1, span: 2]

    alias Cupel.OpenTelemetry.Exporter
    alias Cupel.Store

    @resource :otel_resource.create([])

    setup do
      cfg = config([])
      test_pid = self()

      sink = fn span_map ->
        send(test_pid, {:stored, Store.insert_all([span_map], config: cfg)})
      end

      %{cfg: cfg, sink: sink}
    end

    defp export!(records, init) do
      {:ok, state} = Exporter.init(init)
      assert Exporter.export(:traces, table(records), @resource, state) == :ok
      for _ <- records, do: assert_received({:stored, {:ok, %{invalid: 0}}})
      :ok
    end

    defp roots(cfg) do
      {:ok, spans} = Store.list_traces(config: cfg)
      spans |> Enum.map(& &1.name) |> Enum.sort()
    end

    defp trace_spans(trace_id, cfg) do
      {:ok, %{spans: spans}} = Store.get_trace(hex(trace_id, 32), config: cfg)
      Map.new(spans, &{&1.name, &1})
    end

    defp hex(id, width),
      do: id |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")

    defp id(record), do: span(record, :span_id)

    defp http(trace_id), do: record(name: "GET /chat", trace_id: trace_id)

    defp chat(trace_id, parent) do
      record(
        name: "chat",
        trace_id: trace_id,
        parent_span_id: id(parent),
        attributes: %{"gen_ai.operation.name" => "chat", "gen_ai.request.model" => "m"}
      )
    end

    test "an LLM span whose host parent ends in a later batch is a root of the list",
         %{cfg: cfg, sink: sink} do
      root = http(11)
      chat = chat(11, root)

      :ok = export!([chat], %{sink: sink})
      # The host's span ends later and holds no LLM span: not stored.
      {:ok, state} = Exporter.init(%{sink: sink})
      assert Exporter.export(:traces, table([root]), @resource, state) == :ok
      refute_received {:stored, _}

      assert roots(cfg) == ["chat"]
      stored = trace_spans(11, cfg)["chat"]
      assert stored.parent_span_id == nil
      assert stored.attributes["cupel.parent_span_id"] == hex(id(root), 16)
    end

    test "the topmost ancestor in the batch becomes the root; the chain below it stays",
         %{cfg: cfg, sink: sink} do
      root = http(12)
      request = record(name: "POST api", trace_id: 12, parent_span_id: id(root))
      chat = chat(12, request)

      :ok = export!([request, chat], %{sink: sink})
      assert roots(cfg) == ["POST api"]

      spans = trace_spans(12, cfg)
      assert spans["POST api"].parent_span_id == nil
      assert spans["POST api"].attributes["cupel.parent_span_id"] == hex(id(root), 16)
      assert spans["chat"].parent_span_id == hex(id(request), 16)
      refute Map.has_key?(spans["chat"].attributes, "cupel.parent_span_id")
    end

    # The cost of a stateless exporter: an LLM agent span that ends after its children is
    # stored in its own batch, so its children, exported before it, are roots of their own.
    test "an LLM agent that ends in a later batch splits its trace into two roots",
         %{cfg: cfg, sink: sink} do
      root = http(13)

      agent =
        record(
          name: "agent",
          trace_id: 13,
          parent_span_id: id(root),
          attributes: %{"openinference.span.kind" => "AGENT"}
        )

      chat = chat(13, agent)

      :ok = export!([chat], %{sink: sink})
      :ok = export!([agent, root], %{sink: sink})

      assert roots(cfg) == ["GET /chat", "chat"]
      spans = trace_spans(13, cfg)
      assert spans["agent"].parent_span_id == hex(id(root), 16)
      assert spans["chat"].attributes["cupel.parent_span_id"] == hex(id(agent), 16)
    end

    test "with keep_all: true the parent is stored when it arrives, so the link is kept",
         %{cfg: cfg, sink: sink} do
      root = http(14)
      chat = chat(14, root)

      :ok = export!([chat], %{sink: sink, keep_all: true})
      :ok = export!([root], %{sink: sink, keep_all: true})

      assert roots(cfg) == ["GET /chat"]
      spans = trace_spans(14, cfg)
      assert spans["chat"].parent_span_id == hex(id(root), 16)
      refute Map.has_key?(spans["chat"].attributes, "cupel.parent_span_id")
    end

    # Hardening #12 review 5: a parent in the batch that cannot be mapped is not stored, so
    # its child becomes a root, as for a parent missing from the batch.
    for keep_all <- [false, true] do
      test "a parent that fails to map leaves its child a root (keep_all: #{keep_all})",
           %{cfg: cfg, sink: sink} do
        trace_id = if unquote(keep_all), do: 16, else: 15

        agent =
          record(
            name: "agent",
            trace_id: trace_id,
            attributes: %{
              "openinference.span.kind" => "AGENT",
              "gen_ai.usage.input_tokens" => "12.5"
            }
          )

        chat = chat(trace_id, agent)
        {:ok, state} = Exporter.init(%{sink: sink, keep_all: unquote(keep_all)})
        assert Exporter.export(:traces, table([agent, chat]), @resource, state) == :ok
        assert_received {:stored, {:ok, %{invalid: 0}}}
        refute_received {:stored, _}

        assert roots(cfg) == ["chat"]
        stored = trace_spans(trace_id, cfg)["chat"]
        assert stored.attributes["cupel.parent_span_id"] == hex(id(agent), 16)
      end
    end
  end
end
