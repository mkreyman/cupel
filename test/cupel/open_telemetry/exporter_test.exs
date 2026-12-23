defmodule Cupel.OpenTelemetry.ExporterTest do
  use ExUnit.Case, async: true

  import Cupel.Test.OtelRecords, only: [record: 1, table: 1, span: 2]
  import Cupel.Test.LogCapture

  alias Cupel.OpenTelemetry.Exporter

  @resource :otel_resource.create([])

  defp capture_sink do
    test_pid = self()
    fn span -> send(test_pid, {:span, span}) end
  end

  defp export_one(record, init \\ %{}) do
    {:ok, state} =
      init
      |> Map.put_new(:sink, capture_sink())
      |> Map.put_new(:keep_all, true)
      |> Exporter.init()

    assert Exporter.export(:traces, table([record]), @resource, state) == :ok
    assert_received {:span, span}
    span
  end

  # TC-1.7.2
  describe "init/1 and shutdown/1" do
    test "defaults and overrides" do
      {:ok, s} = Exporter.init(%{})
      assert s.scope_attribute == "cupel.scope"
      assert s.instance == Cupel
      assert is_function(s.sink, 1)
      assert Exporter.shutdown(s) == :ok

      sink = capture_sink()
      {:ok, s2} = Exporter.init(%{scope_attribute: "tenant.id", sink: sink})
      assert s2.scope_attribute == "tenant.id"
      assert s2.sink == sink
    end

    # Gap analysis G2: the default sink redacts in the exporting process, with the started
    # instance's redactors, before the span reaches the writer's mailbox.
    test "the default sink casts the redacted span to the instance's writer" do
      inst = Cupel.DataCase.unique_name()
      ssn = ~r/\d{3}-\d{2}-\d{4}/

      start_supervised!(
        {Cupel,
         repo: Cupel.Test.Repo, name: inst, redactors: [{Cupel.Redactor.Mask, patterns: [ssn]}]}
      )

      writer = Cupel.Fixtures.await_work_tree(inst)
      :ok = :sys.suspend(writer)
      on_exit(fn -> if Process.alive?(writer), do: :sys.resume(writer) end)

      {:ok, s3} = Exporter.init(%{instance: inst})
      s3.sink.(Cupel.Fixtures.span(%{input: "SSN 123-45-6789"}))

      assert {:messages, [{:"$gen_cast", {:span, %{trace_id: _, input: input}, _size}}]} =
               Process.info(writer, :messages)

      assert input == "SSN [REDACTED]"
    end

    test "the default sink of an instance never started sends nothing" do
      inst = Cupel.DataCase.unique_name()
      Process.register(self(), Module.concat(inst, Writer))
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cupel, :writer, :dropped],
        fn _, _, %{name: name, reason: reason}, _ ->
          if name == inst, do: send(test_pid, {:dropped, reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      {:ok, s3} = Exporter.init(%{instance: inst})
      s3.sink.(Cupel.Fixtures.span(%{}))

      assert_receive {:dropped, :not_running}
      refute_received {:"$gen_cast", _}
    end

    test "the default sink bounds the mailbox by the started instance's writer_buffer_size" do
      inst = Cupel.DataCase.unique_name()

      # A real instance under this test's unique name; its writer is suspended, so the
      # casts below stay in its mailbox.
      capture_log(fn ->
        start_supervised!({Cupel, repo: Cupel.Test.Repo, name: inst, writer_buffer_size: 1})
      end)

      writer = Cupel.Fixtures.await_work_tree(inst)
      :ok = :sys.suspend(writer)
      on_exit(fn -> if Process.alive?(writer), do: :sys.resume(writer) end)

      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cupel, :writer, :dropped],
        fn _, _, %{name: name, reason: reason}, _ ->
          if name == inst, do: send(test_pid, {:dropped, reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      {:ok, state} = Exporter.init(%{instance: inst})

      # Two spans sit in the suspended writer's mailbox: past a max_queue of 1 (the
      # instance's writer_buffer_size, not enqueue's default 10,000), so the third drops.
      state.sink.(Cupel.Fixtures.span(%{}))
      state.sink.(Cupel.Fixtures.span(%{}))
      refute_received {:dropped, _}
      state.sink.(Cupel.Fixtures.span(%{}))

      assert_received {:dropped, :overloaded}
    end

    # G12: the default sink bounds the writer by the instance's max_writer_bytes, as Cupel's
    # own enqueue path does, not by a default.
    test "the default sink bounds the writer's bytes by the instance's max_writer_bytes" do
      inst = Cupel.DataCase.unique_name()

      # Two spans fit in the suspended writer's mailbox, a third does not.
      span = Cupel.Fixtures.span(%{input: String.duplicate("x", 500)})
      bound = div(:erlang.external_size(span) * 5, 2)

      capture_log(fn ->
        start_supervised!({Cupel, repo: Cupel.Test.Repo, name: inst, max_writer_bytes: bound})
      end)

      writer = Cupel.Fixtures.await_work_tree(inst)
      :ok = :sys.suspend(writer)
      on_exit(fn -> if Process.alive?(writer), do: :sys.resume(writer) end)
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cupel, :writer, :dropped],
        fn _, _, %{name: name, reason: reason}, _ ->
          if name == inst, do: send(test_pid, {:dropped, reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      {:ok, state} = Exporter.init(%{instance: inst})
      state.sink.(span)
      state.sink.(%{span | span_id: "b"})
      refute_received {:dropped, _}
      state.sink.(%{span | span_id: "c"})

      assert_received {:dropped, :overloaded}
    end
  end

  # TC-1.7.3
  describe "export/4 over a table of span records" do
    test "maps parent, child, error and remote-parent spans" do
      parent = record(name: "agent", trace_id: 1)
      child = record(name: "chat", trace_id: 1, parent_span_id: span_id(parent))

      error =
        record(
          name: "failing",
          trace_id: 1,
          parent_span_id: span_id(parent),
          status: {:error, "rate limited"}
        )

      remote_parent = 0xABC

      continued =
        record(name: "continued", parent_span_id: remote_parent, parent_span_is_remote: true)

      {:ok, state} = Exporter.init(%{sink: capture_sink(), keep_all: true})

      assert Exporter.export(:traces, table([parent, child, error, continued]), @resource, state) ==
               :ok

      spans = for _ <- 1..4, do: assert_received_span()
      by_name = Map.new(spans, &{&1.name, &1})

      assert by_name["agent"].trace_id == "00000000000000000000000000000001"
      assert by_name["agent"].parent_span_id == nil
      assert String.length(by_name["agent"].span_id) == 16
      assert by_name["agent"].span_id =~ ~r/\A[0-9a-f]{16}\z/
      assert by_name["chat"].parent_span_id == by_name["agent"].span_id

      assert by_name["failing"].status == :error
      assert by_name["failing"].error == "rate limited"
      assert by_name["chat"].status == :ok
      assert by_name["chat"].error == nil

      assert by_name["continued"].parent_span_id == nil
      assert by_name["continued"].attributes["cupel.remote_parent_span_id"] == "0000000000000abc"

      assert %DateTime{time_zone: "Etc/UTC"} = by_name["chat"].started_at
      assert by_name["chat"].duration_us == 1_500
      assert by_name["chat"].cost == nil

      # Every span map carries the full Cupel.span_map key set.
      assert Map.keys(by_name["chat"]) |> Enum.sort() ==
               Cupel.Fixtures.span() |> Map.keys() |> Enum.sort()
    end

    test "the start time is the record's wall-clock start" do
      start = :erlang.monotonic_time()
      span = export_one(record(start_time: start))
      expected = :opentelemetry.convert_timestamp(start, :microsecond)
      assert DateTime.to_unix(span.started_at, :microsecond) == expected
    end

    test "export/3, the call the SDK's span processors make, exports traces" do
      # opentelemetry 1.7.0 otel_exporter_traces:export/3 calls Module:export(Tab, Resource,
      # Config); with only export/4 the batch processor fails with undefined function.
      {:ok, state} = Exporter.init(%{sink: capture_sink(), keep_all: true})
      assert Exporter.export(table([record(name: "via-sdk")]), @resource, state) == :ok
      assert_received {:span, %{name: "via-sdk"}}

      assert :otel_exporter_traces.export(
               {Exporter, state},
               table([record(name: "dispatch")]),
               @resource
             ) == :ok

      assert_received {:span, %{name: "dispatch"}}
    end

    test "logs and metrics are ignored" do
      {:ok, state} = Exporter.init(%{sink: capture_sink(), keep_all: true})
      tab = table([record(name: "x")])

      assert Exporter.export(:logs, tab, @resource, state) == :ok
      assert Exporter.export(:metrics, tab, @resource, state) == :ok
      refute_received {:span, _}
    end

    test "a span with no status, no attributes and no end time still maps" do
      rec = span(record(name: "bare"), end_time: :undefined, attributes: :undefined)
      span = export_one(rec)
      assert span.duration_us == nil
      assert span.attributes == %{}
      assert span.kind == :other
    end
  end

  # TC-1.7.4
  test "GenAI and OpenInference attribute sets for one call map alike" do
    messages_in = ~s([{"role":"user","content":"hi"}])
    messages_out = ~s([{"role":"assistant","content":"hello"}])

    genai =
      record(
        attributes: %{
          "gen_ai.operation.name" => "chat",
          "gen_ai.provider.name" => "anthropic",
          "gen_ai.request.model" => "claude-x",
          "gen_ai.usage.input_tokens" => 120,
          "gen_ai.usage.output_tokens" => 40,
          "gen_ai.input.messages" => messages_in,
          "gen_ai.output.messages" => messages_out
        }
      )

    openinference =
      record(
        attributes: %{
          "openinference.span.kind" => "LLM",
          "llm.provider" => "anthropic",
          "llm.model_name" => "claude-x",
          "llm.token_count.prompt" => 120,
          "llm.token_count.completion" => 40,
          "input.value" => messages_in,
          "output.value" => messages_out
        }
      )

    keys = [:kind, :model, :provider, :input_tokens, :output_tokens, :input, :output]
    a = genai |> export_one() |> Map.take(keys)
    b = openinference |> export_one() |> Map.take(keys)

    assert a == b

    assert a == %{
             kind: :llm,
             model: "claude-x",
             provider: "anthropic",
             input_tokens: 120,
             output_tokens: 40,
             input: [%{"role" => "user", "content" => "hi"}],
             output: [%{"role" => "assistant", "content" => "hello"}]
           }
  end

  describe "the mapping table" do
    test "every OpenInference kind and GenAI operation" do
      for {value, kind} <- [
            {"LLM", :llm},
            {"TOOL", :tool},
            {"AGENT", :agent},
            {"CHAIN", :chain},
            {"RETRIEVER", :retriever},
            {"EMBEDDING", :embedding},
            {"RERANKER", :other},
            {"GUARDRAIL", :other},
            {"EVALUATOR", :other},
            {"PROMPT", :other},
            {"DECISION", :other},
            {"SOMETHING_NEW", :other}
          ] do
        assert export_one(record(attributes: %{"openinference.span.kind" => value})).kind == kind
      end

      for {value, kind} <- [
            {"chat", :llm},
            {"text_completion", :llm},
            {"generate_content", :llm},
            {"embeddings", :embedding},
            {"execute_tool", :tool},
            {"invoke_agent", :agent},
            {"create_agent", :agent},
            {"retrieval", :retriever},
            {"invoke_workflow", :chain},
            {"unknown_op", :other}
          ] do
        assert export_one(record(attributes: %{"gen_ai.operation.name" => value})).kind == kind
      end
    end

    test "OpenInference kind wins over the GenAI operation; request model over response" do
      span =
        export_one(
          record(
            attributes: %{
              "openinference.span.kind" => "AGENT",
              "gen_ai.operation.name" => "chat",
              "gen_ai.request.model" => "asked",
              "gen_ai.response.model" => "answered",
              "llm.model_name" => "oi"
            }
          )
        )

      assert span.kind == :agent
      assert span.model == "asked"
    end

    test "provider precedence: gen_ai.provider.name, gen_ai.system, llm.provider, llm.system" do
      assert export_one(record(attributes: %{"llm.system" => "openai"})).provider == "openai"

      assert export_one(
               record(attributes: %{"llm.system" => "openai", "llm.provider" => "azure"})
             ).provider ==
               "azure"
    end

    test "a tool span's name and its arguments and result" do
      span =
        export_one(
          record(
            name: "execute_tool create_ticket",
            attributes: %{
              "gen_ai.operation.name" => "execute_tool",
              "gen_ai.tool.name" => "create_ticket",
              "gen_ai.tool.call.arguments" => ~s({"title":"x"}),
              "gen_ai.tool.call.result" => ~s({"id":7})
            }
          )
        )

      assert span.kind == :tool
      assert span.name == "create_ticket"
      assert span.input == %{"title" => "x"}
      assert span.output == %{"id" => 7}
      assert span.attributes == %{"gen_ai.operation.name" => "execute_tool"}

      oi =
        export_one(
          record(
            name: "tool",
            attributes: %{"openinference.span.kind" => "TOOL", "tool.name" => "search"}
          )
        )

      assert oi.name == "search"
    end

    test "a non-tool span keeps its own name and its tool.name attribute" do
      span = export_one(record(name: "chat", attributes: %{"tool.name" => "x"}))
      assert span.name == "chat"
      assert span.attributes == %{"tool.name" => "x"}
    end

    test "error falls back to error.type when the status has no message" do
      span =
        export_one(record(status: {:error, ""}, attributes: %{"error.type" => "timeout"}))

      assert span.status == :error
      assert span.error == "timeout"
      assert span.attributes == %{}

      ok = export_one(record(status: :ok, attributes: %{"error.type" => "timeout"}))
      assert ok.error == nil
      assert ok.attributes == %{"error.type" => "timeout"}
    end

    test "a non-JSON string input is stored as given; integer-like token strings parse" do
      span =
        export_one(
          record(
            attributes: %{
              "input.value" => "plain text",
              "llm.token_count.prompt" => "12",
              "llm.token_count.completion" => 3.0
            }
          )
        )

      assert span.input == "plain text"
      assert span.input_tokens == 12
      assert span.output_tokens == 3
    end

    test "atom attribute keys are read as strings" do
      span = export_one(record(attributes: %{"gen_ai.request.model": "m", other: 1}))
      assert span.model == "m"
      assert span.attributes == %{"other" => 1}
    end

    test "llm cost and token totals stay in attributes" do
      attrs = %{"llm.token_count.total" => 160, "llm.cost.total" => 0.01}
      assert export_one(record(attributes: attrs)).attributes == attrs
    end
  end

  # Review #6 finding 6: content attributes move into input and output.
  describe "content attributes" do
    test "flattened message keys join the main value under a structured input and output" do
      span =
        export_one(
          record(
            attributes: %{
              "input.value" => ~s([{"role":"user","content":"hi"}]),
              "llm.input_messages.0.message.role" => "user",
              "llm.input_messages.0.message.content" => "hi",
              "llm.prompt_template.variables" => ~s({"name":"x"}),
              "output.value" => "hello",
              "llm.output_messages.0.message.content" => "hello",
              "llm.token_count.total" => 3
            }
          )
        )

      assert span.input == %{
               "value" => [%{"role" => "user", "content" => "hi"}],
               "attributes" => %{
                 "llm.input_messages.0.message.role" => "user",
                 "llm.input_messages.0.message.content" => "hi",
                 "llm.prompt_template.variables" => %{"name" => "x"}
               }
             }

      assert span.output == %{
               "value" => "hello",
               "attributes" => %{"llm.output_messages.0.message.content" => "hello"}
             }

      assert span.attributes == %{"llm.token_count.total" => 3}
    end

    test "without a main key the content sits under attributes alone" do
      span =
        export_one(
          record(
            attributes: %{
              "gen_ai.system_instructions" => "be brief",
              "retrieval.documents.0.document.content" => "doc"
            }
          )
        )

      assert span.input == %{"attributes" => %{"gen_ai.system_instructions" => "be brief"}}

      assert span.output == %{
               "attributes" => %{"retrieval.documents.0.document.content" => "doc"}
             }

      assert span.attributes == %{}
    end

    test "a main key that loses precedence is kept, not dropped" do
      span =
        export_one(
          record(
            attributes: %{
              "gen_ai.input.messages" => ~s([{"role":"user","content":"a"}]),
              "input.value" => "b"
            }
          )
        )

      assert span.input == %{
               "value" => [%{"role" => "user", "content" => "a"}],
               "attributes" => %{"input.value" => "b"}
             }
    end

    test "every content key of both conventions leaves attributes; lookalikes stay" do
      input_side = [
        "input.value",
        "gen_ai.input.messages",
        "gen_ai.tool.call.arguments",
        "gen_ai.system_instructions",
        "gen_ai.retrieval.query.text",
        "tool.parameters",
        "reranker.query",
        "embedding.text",
        "audio.transcript",
        "llm.input_messages.0.message.content",
        "llm.prompts.0.prompt.text",
        "llm.prompt_template.template",
        "input.documents.0.document.content",
        "gen_ai.prompt",
        "gen_ai.prompt.0.content",
        "tool_call.function.arguments",
        "message.content",
        "message_content.text",
        "document.content",
        "reranker.input_documents.0.document.content",
        "embedding.embeddings.0.embedding.text"
      ]

      output_side = [
        "output.value",
        "gen_ai.output.messages",
        "gen_ai.tool.call.result",
        "llm.function_call",
        "gen_ai.evaluation.explanation",
        "evaluation.explanation",
        "annotation.explanation",
        "llm.output_messages.0.message.content",
        "llm.choices.0.completion.text",
        "output.documents.0.document.content",
        "gen_ai.completion",
        "gen_ai.completion.0.content",
        "retrieval.documents.0.document.content",
        "gen_ai.retrieval.documents",
        "reranker.output_documents.0.document.content"
      ]

      kept = %{
        "gen_ai.prompt.name" => "p",
        "messages_sent" => "n",
        "llm.tools.0.tool.json_schema" => "{}",
        "gen_ai.usage.input_tokens.extra" => "x"
      }

      attrs =
        Map.merge(kept, Map.new(input_side ++ output_side, &{&1, "text of " <> &1}))

      span = export_one(record(attributes: attrs))

      assert span.attributes == kept

      everything_in = Map.put(span.input["attributes"], "value", span.input["value"])
      everything_out = Map.put(span.output["attributes"], "value", span.output["value"])

      for key <- input_side do
        assert ("text of " <> key) in Map.values(everything_in), key
      end

      for key <- output_side do
        assert ("text of " <> key) in Map.values(everything_out), key
      end
    end

    test "a nil content value is dropped; a JSON scalar string stays a string" do
      span =
        export_one(
          record(
            attributes: %{
              "input.value" => "123456789",
              "output.value" => "true",
              "llm.output_messages.0.message.content" => nil
            }
          )
        )

      assert span.input == "123456789"
      assert span.output == "true"
      assert span.attributes == %{}
    end
  end

  # #17 item 1: both conventions count the cached tokens inside the input tokens.
  test "cache token counts are taken out of the input tokens" do
    keys = [:input_tokens, :cache_read_tokens, :cache_write_tokens, :attributes]

    for attributes <- [
          %{
            "gen_ai.usage.input_tokens" => 1_200,
            "gen_ai.usage.cache_read.input_tokens" => 900,
            "gen_ai.usage.cache_write.input_tokens" => 100
          },
          %{
            "gen_ai.usage.input_tokens" => 1_200,
            "gen_ai.usage.cache_read.input_tokens" => 900,
            "gen_ai.usage.cache_creation.input_tokens" => "100"
          },
          %{
            "openinference.span.kind" => "LLM",
            "llm.token_count.prompt" => 1_200,
            "llm.token_count.prompt_details.cache_read" => 900,
            "llm.token_count.prompt_details.cache_write" => 100
          }
        ] do
      assert [attributes: attributes] |> record() |> export_one() |> Map.take(keys) == %{
               input_tokens: 200,
               cache_read_tokens: 900,
               cache_write_tokens: 100,
               attributes: %{}
             }
    end

    # Fewer input tokens than cached ones: the count already leaves them out.
    apart = %{
      "gen_ai.usage.input_tokens" => 200,
      "gen_ai.usage.cache_read.input_tokens" => 900
    }

    assert %{input_tokens: 200, cache_read_tokens: 900, cache_write_tokens: nil} =
             [attributes: apart] |> record() |> export_one()
  end

  # LangChain.OpenTelemetry copies Anthropic's input count, which leaves cached tokens out.
  test "LangChain's Anthropic input tokens are stored as given" do
    attributes = %{
      "gen_ai.provider.name" => "anthropic",
      "gen_ai.usage.input_tokens" => 5_000,
      "gen_ai.usage.cache_read.input_tokens" => 1_000
    }

    langchain = {:instrumentation_scope, "langchain", "0.18.0", :undefined}
    other = {:instrumentation_scope, "req_llm", "1.33.0", :undefined}
    openai = %{attributes | "gen_ai.provider.name" => "openai"}

    for {scope, attributes, expected} <- [
          {langchain, attributes, 5_000},
          {langchain, openai, 4_000},
          {other, attributes, 4_000}
        ] do
      span = export_one(record(attributes: attributes, instrumentation_scope: scope))
      assert {span.input_tokens, span.cache_read_tokens} == {expected, 1_000}
    end
  end

  test "the operation name sets the kind and stays, so usage can be grouped by it" do
    span = export_one(record(attributes: %{"gen_ai.operation.name" => "chat"}))
    assert {span.kind, span.attributes} == {:llm, %{"gen_ai.operation.name" => "chat"}}
  end

  # TC-1.7.5
  test "unknown attributes are kept, consumed and deprecated ones are not" do
    span =
      export_one(
        record(
          attributes: %{
            "gen_ai.system" => "openai",
            "gen_ai.usage.prompt_tokens" => 9,
            "gen_ai.request.temperature" => 0.2,
            "http.status_code" => 200
          }
        )
      )

    assert span.provider == "openai"
    assert span.input_tokens == 9
    assert span.attributes == %{"gen_ai.request.temperature" => 0.2, "http.status_code" => 200}
  end

  test "a deprecated alias is consumed even when the current key wins" do
    span =
      export_one(
        record(
          attributes: %{
            "gen_ai.usage.output_tokens" => 5,
            "gen_ai.usage.completion_tokens" => 99
          }
        )
      )

    assert span.output_tokens == 5
    assert span.attributes == %{}
  end

  # TC-1.7.6
  describe "scope" do
    test "from the default key, absent, and two scopes in one batch" do
      records = [
        record(name: "a", attributes: %{"cupel.scope" => "a"}),
        record(name: "b", attributes: %{"cupel.scope" => "b"}),
        record(name: "t", attributes: %{"tenant.id" => 7}),
        record(name: "none")
      ]

      {:ok, state} = Exporter.init(%{sink: capture_sink(), keep_all: true})
      assert Exporter.export(:traces, table(records), @resource, state) == :ok

      spans = Map.new(for(_ <- 1..4, do: assert_received_span()), &{&1.name, &1})

      assert spans["a"].scope == "a"
      assert spans["b"].scope == "b"
      assert spans["t"].scope == nil
      assert spans["none"].scope == nil
      refute Enum.any?(Map.values(spans), &Map.has_key?(&1.attributes, "cupel.scope"))
      assert spans["t"].attributes == %{"tenant.id" => 7}
    end

    test "from a configured key, converted to a string and removed" do
      span =
        export_one(record(attributes: %{"tenant.id" => 7, "cupel.scope" => "a"}), %{
          scope_attribute: "tenant.id"
        })

      assert span.scope == "7"
      assert span.attributes == %{"cupel.scope" => "a"}
    end
  end

  # TC-1.7.7
  describe "failures are telemetry, never a raise" do
    setup do
      inst = Cupel.DataCase.unique_name()
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cupel, :internal_error],
        fn _, measurements, %{name: name} = metadata, _ ->
          if name == inst, do: send(test_pid, {:internal_error, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
      {:ok, inst: inst}
    end

    test "a bad record is skipped and the rest of the batch is sent", %{inst: inst} do
      good = record(name: "good")
      bad = record(name: "bad", attributes: %{"gen_ai.usage.input_tokens" => "many"})
      {:ok, state} = Exporter.init(%{instance: inst, sink: capture_sink(), keep_all: true})

      # capture_log sees every process's lines, and other async tests log too (the
      # no-redactor warning), so only lines carrying this process's pid count.
      tag = "pid=#{:erlang.pid_to_list(self())}"

      log =
        capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
          assert Exporter.export(:traces, table([good, bad]), @resource, state) == :ok
        end)
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, tag))

      assert_received {:span, %{name: "good"}}
      refute_received {:span, _}

      assert_received {:internal_error, %{count: 1},
                       %{function: :export, kind: :error, span_name: "bad", reason: reason}}

      # The exception's module, never the record's value (gap analysis G2).
      assert reason =~ ~r/^[A-Z][A-Za-z0-9_.]*$/
      refute reason =~ "many"
      refute_received {:internal_error, _, _}
      assert log == []
    end

    test "a sink that raises for one record", %{inst: inst} do
      test_pid = self()

      sink = fn
        %{name: "good"} -> raise "sink down"
        span -> send(test_pid, {:span, span})
      end

      {:ok, state} = Exporter.init(%{instance: inst, sink: sink, keep_all: true})
      records = [record(name: "good"), record(name: "other")]

      assert Exporter.export(:traces, table(records), @resource, state) == :ok
      assert_received {:span, %{name: "other"}}
      assert_received {:internal_error, %{count: 1}, %{span_name: "good", kind: :error}}
      refute_received {:internal_error, _, _}
    end

    test "a sink that exits or throws is caught the same way", %{inst: inst} do
      for {sink, kind} <- [{fn _ -> exit(:gone) end, :exit}, {fn _ -> throw(:nope) end, :throw}] do
        {:ok, state} = Exporter.init(%{instance: inst, sink: sink, keep_all: true})
        assert Exporter.export(:traces, table([record(name: "x")]), @resource, state) == :ok
        assert_received {:internal_error, _, %{kind: ^kind, span_name: "x"}}
      end
    end

    test "an unreadable table ends the batch with one event", %{inst: inst} do
      {:ok, state} = Exporter.init(%{instance: inst, sink: capture_sink(), keep_all: true})
      tab = table([record(name: "x")])
      :ets.delete(tab)

      assert Exporter.export(:traces, tab, @resource, state) == :ok
      assert_received {:internal_error, %{count: 1}, %{span_name: nil, function: :export}}
      refute_received {:span, _}
    end

    test "a record that is not a span is skipped with span_name nil", %{inst: inst} do
      {:ok, state} = Exporter.init(%{instance: inst, sink: capture_sink(), keep_all: true})
      tab = :ets.new(:junk, [:set, :public])
      :ets.insert(tab, {:not_a_span, 1})

      assert Exporter.export(:traces, tab, @resource, state) == :ok
      assert_received {:internal_error, _, %{span_name: nil}}
    end
  end

  defp assert_received_span do
    assert_received {:span, span}
    span
  end

  defp exported_names(records, init) do
    {:ok, state} = Exporter.init(Map.put(init, :sink, capture_sink()))
    assert Exporter.export(:traces, table(records), @resource, state) == :ok
    received_names([])
  end

  defp received_names(acc) do
    receive do
      {:span, %{name: name}} -> received_names([name | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  # Hardening #11 item 10: a host's HTTP and SQL spans are not LLM spans and are not stored.
  describe "which records are stored" do
    setup do
      root = record(name: "GET /chat", trace_id: 7, attributes: %{"http.method" => "GET"})

      sql =
        record(
          name: "my_app.repo.query:orders",
          trace_id: 7,
          parent_span_id: span_id(root),
          attributes: %{"db.statement" => "SELECT 1", "db.sql.table" => "orders"}
        )

      agent =
        record(
          name: "agent",
          trace_id: 7,
          parent_span_id: span_id(root),
          attributes: %{"openinference.span.kind" => "AGENT"}
        )

      chat =
        record(
          name: "chat",
          trace_id: 7,
          parent_span_id: span_id(agent),
          attributes: %{"gen_ai.operation.name" => "chat", "gen_ai.request.model" => "m"}
        )

      other_root = record(name: "GET /health", attributes: %{"http.method" => "GET"})

      other_sql =
        record(
          name: "my_app.repo.query:users",
          parent_span_id: span_id(other_root),
          attributes: %{"db.sql.table" => "users"}
        )

      own =
        record(
          name: "my_app.repo.query:cupel_spans",
          attributes: %{"db.sql.table" => "cupel_spans", "db.statement" => "INSERT"}
        )

      %{records: [root, sql, agent, chat, other_root, other_sql, own]}
    end

    test "by default, records with a GenAI or OpenInference attribute and their ancestors",
         %{records: records} do
      assert exported_names(records, %{}) == ["GET /chat", "agent", "chat"]
    end

    test "with keep_all: true, every record but Cupel's own queries", %{records: records} do
      assert exported_names(records, %{keep_all: true}) ==
               Enum.sort([
                 "GET /chat",
                 "my_app.repo.query:orders",
                 "agent",
                 "chat",
                 "GET /health",
                 "my_app.repo.query:users"
               ])
    end

    test "a GenAI span whose parent is in a later batch is stored without it" do
      chat =
        record(
          name: "chat",
          parent_span_id: 0xDEAD,
          attributes: %{"gen_ai.system" => "openai"}
        )

      assert exported_names([chat], %{}) == ["chat"]
    end

    test "an ancestor chain is followed through records that are not LLM spans" do
      root = record(name: "root", trace_id: 9)
      mid = record(name: "mid", trace_id: 9, parent_span_id: span_id(root))

      leaf =
        record(
          name: "leaf",
          trace_id: 9,
          parent_span_id: span_id(mid),
          attributes: %{"gen_ai.usage.input_tokens" => 3}
        )

      lone = record(name: "lone", trace_id: 9, parent_span_id: span_id(root))
      assert exported_names([root, mid, leaf, lone], %{}) == ["leaf", "mid", "root"]
    end

    # Hardening #11 item 13, reproduced: the trace id is the caller's. Documented in the
    # moduledoc ("Trace ids come from the caller"); not rewritten, since the request's
    # child spans carry it too and may arrive in later batches.
    test "two requests continuing one remote trace id are stored as roots of one trace" do
      forged = 0xF00D

      records =
        for {tenant, parent} <- [{"a", 0x1}, {"b", 0x2}] do
          record(
            name: "chat-#{tenant}",
            trace_id: forged,
            parent_span_id: parent,
            parent_span_is_remote: true,
            attributes: %{"gen_ai.system" => "openai", "cupel.scope" => tenant}
          )
        end

      {:ok, state} = Exporter.init(%{sink: capture_sink()})
      assert Exporter.export(:traces, table(records), @resource, state) == :ok
      spans = [assert_received_span(), assert_received_span()]

      assert Enum.map(spans, & &1.trace_id) |> Enum.uniq() ==
               ["0000000000000000000000000000f00d"]

      assert Enum.all?(spans, &is_nil(&1.parent_span_id))

      assert spans |> Enum.map(& &1.attributes["cupel.remote_parent_span_id"]) |> Enum.sort() ==
               ["0000000000000001", "0000000000000002"]
    end

    test "init/1 refuses a keep_all that is not a boolean by keeping the default" do
      {:ok, state} = Exporter.init(%{keep_all: "yes"})
      assert state.keep_all == false
    end
  end

  defp span_id(record), do: span(record, :span_id)
end
