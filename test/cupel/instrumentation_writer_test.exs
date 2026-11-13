defmodule Cupel.InstrumentationWriterTest do
  use Cupel.DataCase, async: true

  alias Ecto.Adapters.SQL.Sandbox

  # TC-1.6.10 (the Guardian step of its preconditions waits for US-1.18, which adds it)
  test "the default sink bounds the writer's mailbox by the instance's writer_buffer_size" do
    inst = unique_name()
    start_supervised!({Cupel, name: inst, repo: Repo, writer_buffer_size: 1})
    writer = Module.concat(inst, Writer)
    Sandbox.allow(Repo, self(), Process.whereis(writer))

    test = self()
    id = {__MODULE__, inst}

    :telemetry.attach(
      id,
      [:cupel, :writer, :dropped],
      fn _, measurements, metadata, _ ->
        if metadata.writer == writer, do: send(test, {:dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    :sys.suspend(writer)
    for _ <- 1..3, do: assert(Cupel.trace("t", [instance: inst], fn -> :ok end) == :ok)
    assert_receive {:dropped, %{count: 1}, %{reason: :overloaded, name: ^inst}}
    :sys.resume(writer)
  end

  # Definition of done 1, against the real writer and store.
  test "a trace with a nested annotated span is stored as two rows of one trace" do
    inst = unique_name()
    start_supervised!({Cupel, name: inst, repo: Repo})
    writer = Module.concat(inst, Writer)
    Sandbox.allow(Repo, self(), Process.whereis(writer))

    Cupel.trace("demo", [scope: "t1", instance: inst], fn ->
      Cupel.span("llm", [kind: :llm], fn -> Cupel.annotate(model: "m", input_tokens: 3) end)
    end)

    assert Cupel.Writer.flush(writer) == :ok
    assert {:ok, [root]} = Cupel.Store.list_traces(config: config(name: inst), scopes: ["t1"])

    assert {:ok, %{spans: [^root, llm], truncated: false}} =
             Cupel.Store.get_trace(root.trace_id, config: config(name: inst))

    assert llm.parent_span_id == root.span_id
    assert {llm.model, llm.input_tokens, llm.scope} == {"m", 3, "t1"}
  end
end
