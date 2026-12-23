if Code.ensure_loaded?(:otel_exporter) do
  defmodule Cupel.OpenTelemetry.ExporterStoreTest do
    # Review #6 finding 6: with HashContent as the only content redactor, no prompt,
    # completion, message, tool or document text an OpenTelemetry span carries is stored in
    # clear, in any column.
    use Cupel.DataCase, async: true

    import Cupel.Test.OtelRecords, only: [record: 1, table: 1, span: 2]

    alias Cupel.OpenTelemetry.Exporter
    alias Ecto.Adapters.SQL.Sandbox

    @resource :otel_resource.create([])
    @phi ["Jane Doe", "1970-01-01"]

    defp phi(text), do: text <> " Jane Doe, DOB 1970-01-01"

    defp openinference_llm do
      record(
        name: "oi-llm",
        attributes: %{
          "openinference.span.kind" => "LLM",
          "llm.model_name" => "m",
          "llm.token_count.total" => 5,
          "input.value" => phi("asks about"),
          "output.value" => phi("answer for"),
          "llm.input_messages.0.message.role" => "user",
          "llm.input_messages.0.message.content" => phi("Patient"),
          "llm.input_messages.1.message.contents.0.message_content.text" => phi("part"),
          "llm.output_messages.0.message.role" => "assistant",
          "llm.output_messages.0.message.content" => phi("Reply"),
          "llm.output_messages.0.message.tool_calls.0.tool_call.function.arguments" =>
            ~s({"patient":"Jane Doe, DOB 1970-01-01"}),
          "llm.prompts.0.prompt.text" => phi("legacy prompt"),
          "llm.choices.0.completion.text" => phi("legacy completion"),
          "llm.prompt_template.template" => phi("Template"),
          "llm.prompt_template.variables" => ~s({"name":"Jane Doe, DOB 1970-01-01"}),
          "llm.function_call" => ~s({"arguments":"Jane Doe, DOB 1970-01-01"})
        }
      )
    end

    defp genai_llm do
      record(
        name: "genai-chat",
        attributes: %{
          "gen_ai.operation.name" => "chat",
          "gen_ai.request.model" => "m",
          "gen_ai.system_instructions" =>
            ~s([{"type":"text","content":"Treat Jane Doe, DOB 1970-01-01"}]),
          "gen_ai.input.messages" =>
            ~s([{"role":"user","parts":[{"type":"text","content":"Jane Doe, DOB 1970-01-01"}]}]),
          "gen_ai.output.messages" =>
            ~s([{"role":"assistant","parts":[{"type":"text","content":"Jane Doe"}]}]),
          "gen_ai.prompt" => phi("deprecated prompt"),
          "gen_ai.prompt.0.content" => phi("flattened prompt"),
          "gen_ai.completion" => phi("deprecated completion"),
          "gen_ai.completion.0.content" => phi("flattened completion"),
          "http.status_code" => 200
        }
      )
    end

    defp tool_and_retrieval do
      [
        record(
          name: "lookup",
          attributes: %{
            "gen_ai.operation.name" => "execute_tool",
            "gen_ai.tool.name" => "lookup",
            "gen_ai.tool.call.arguments" => ~s({"q":"Jane Doe, DOB 1970-01-01"}),
            "gen_ai.tool.call.result" => ~s({"chart":"Jane Doe, DOB 1970-01-01"}),
            "input.value" => phi("oi input on a genai tool span"),
            "tool.parameters" => ~s({"q":"Jane Doe, DOB 1970-01-01"}),
            "tool_call.function.arguments" => ~s({"q":"Jane Doe, DOB 1970-01-01"})
          }
        ),
        record(
          name: "retriever",
          attributes: %{
            "openinference.span.kind" => "RETRIEVER",
            "retrieval.documents.0.document.content" => phi("chart of"),
            "retrieval.documents.0.document.id" => "d1",
            "gen_ai.retrieval.query.text" => phi("find"),
            "gen_ai.retrieval.documents" => ~s([{"id":"d1","content":"Jane Doe, DOB 1970-01-01"}])
          }
        ),
        record(
          name: "reranker",
          attributes: %{
            "openinference.span.kind" => "RERANKER",
            "reranker.query" => phi("rank"),
            "reranker.input_documents.0.document.content" => phi("in doc"),
            "reranker.output_documents.0.document.content" => phi("out doc")
          }
        ),
        record(
          name: "embedding",
          attributes: %{
            "openinference.span.kind" => "EMBEDDING",
            "embedding.embeddings.0.embedding.text" => phi("embed"),
            "embedding.text" => phi("embed text")
          }
        )
      ]
    end

    test "HashContent alone leaves no prompt or completion text in clear in any stored column" do
      inst = unique_name()
      salt = "test-salt"

      start_supervised!(
        {Cupel, name: inst, repo: Repo, redactors: [{Cupel.Redactor.HashContent, salt: salt}]}
      )

      writer = Module.concat(inst, Writer)
      Sandbox.allow(Repo, self(), await_work_tree(inst))

      {:ok, state} = Exporter.init(%{instance: inst})
      records = [openinference_llm(), genai_llm() | tool_and_retrieval()]
      assert Exporter.export(:traces, table(records), @resource, state) == :ok
      assert Cupel.Writer.flush(writer) == :ok

      names = Enum.map(records, &span(&1, :name))

      %{rows: rows} =
        Repo.query!(
          "SELECT name, input::text, output::text, attributes::text FROM cupel_spans " <>
            "WHERE name = ANY($1)",
          [names]
        )

      assert length(rows) == length(records)

      for [name, input, output, attributes] <- rows,
          {column, text} <- [input: input, output: output, attributes: attributes],
          phi <- @phi do
        refute String.contains?(text || "", phi),
               "#{name} stored #{inspect(phi)} in clear in #{column}: #{text}"
      end

      by_name = Map.new(rows, fn [name | cols] -> {name, cols} end)

      # Attributes that carry no content are still kept.
      [_, _, oi_attrs] = by_name["oi-llm"]
      assert Jason.decode!(oi_attrs) == %{"llm.token_count.total" => 5}
      [_, _, genai_attrs] = by_name["genai-chat"]

      assert Jason.decode!(genai_attrs) == %{
               "gen_ai.operation.name" => "chat",
               "http.status_code" => 200
             }

      [_, _, retriever_attrs] = by_name["retriever"]
      assert Jason.decode!(retriever_attrs) == %{}
    end
  end
end
