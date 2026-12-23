defmodule Cupel.InstrumentationTest do
  use ExUnit.Case, async: true

  alias Cupel.Context
  alias Cupel.Test.LogCapture

  setup do
    test_pid = self()
    %{sink: fn span -> send(test_pid, {:span, span}) end}
  end

  # The next n spans, in the order they were sent (a child before its parent).
  defp collect(n), do: for(_ <- 1..n, do: receive_span())

  defp receive_span do
    assert_receive {:span, span}
    span
  end

  # TC-1.6.1
  test "trace/3 returns the value and sends one well-formed root span", %{sink: sink} do
    assert Cupel.trace("agent.run", [sink: sink, kind: :agent], fn -> 42 end) == 42

    assert_received {:span, span}
    refute_received {:span, _}

    assert span.trace_id =~ ~r/^[0-9a-f]{32}$/
    assert span.span_id =~ ~r/^[0-9a-f]{16}$/
    refute span.trace_id == String.duplicate("0", 32)
    refute span.span_id == String.duplicate("0", 16)
    assert span.parent_span_id == nil
    assert span.name == "agent.run"
    assert span.kind == :agent
    assert %DateTime{time_zone: "Etc/UTC", microsecond: {_, 6}} = span.started_at
    assert is_integer(span.duration_us) and span.duration_us >= 0
    assert span.status == :ok
    assert span.error == nil
    assert {:ok, _row} = Cupel.Span.to_row(span)
  end

  test "trace/3 defaults the kind to :chain and takes input, model, provider and attributes",
       %{sink: sink} do
    Cupel.trace(
      "t",
      [sink: sink, input: %{"q" => 1}, model: "m", provider: "p", attributes: %{a: 1}],
      fn -> :ok end
    )

    assert_received {:span, span}
    assert span.kind == :chain
    assert span.input == %{"q" => 1}
    assert {span.model, span.provider} == {"m", "p"}
    assert span.attributes == %{"a" => 1}
  end

  test "a trace inside a trace starts a new trace", %{sink: sink} do
    Cupel.trace("outer", [sink: sink], fn -> Cupel.trace("inner", [sink: sink], fn -> :ok end) end)

    [inner, outer] = collect(2)
    assert inner.parent_span_id == nil
    refute inner.trace_id == outer.trace_id
  end

  # TC-1.6.2
  test "span/3 nests under trace/3 and restores the parent context", %{sink: sink} do
    test_pid = self()

    Cupel.trace("root", [sink: sink], fn ->
      Cupel.span("child", [sink: sink], fn -> :ok end)
      send(test_pid, {:after, Context.current()})
    end)

    [child, root] = collect(2)
    assert child.name == "child"
    assert child.parent_span_id == root.span_id
    assert child.trace_id == root.trace_id
    assert_received {:after, after_ctx}
    assert after_ctx.span_id == root.span_id
    assert Context.current() == nil

    assert Cupel.span("orphan", [sink: sink], fn -> :v end) == :v
    assert_received {:span, orphan}
    assert orphan.parent_span_id == nil
  end

  # TC-1.6.3
  describe "a failing function" do
    test "raise records an error span and re-raises with the original stacktrace",
         %{sink: sink} do
      fun = fn -> raise "boom" end

      error =
        try do
          Cupel.trace("t", [sink: sink], fun)
        rescue
          e -> {e, __STACKTRACE__}
        end

      assert {%RuntimeError{message: "boom"}, [{_, name, _, _} | _]} = error
      assert to_string(name) =~ "test a failing function raise"

      assert_received {:span, span}
      assert span.status == :error
      # A sink with no instance started has no host app, so no message is kept (hardening
      # #12 review 1); Cupel.PhiRedactionTest covers a host app's message kept.
      assert span.error =~ "** (RuntimeError) (message withheld, raised in anonymous fn/0 in "
      assert span.attributes["exception.stacktrace"] =~ "instrumentation_test.exs"
      assert Context.current() == nil
    end

    test "throw and exit record error spans and propagate", %{sink: sink} do
      assert catch_throw(Cupel.trace("t", [sink: sink], fn -> throw(:x) end)) == :x
      assert_received {:span, %{status: :error, error: "** (throw) :x"}}

      assert catch_exit(Cupel.trace("t", [sink: sink], fn -> exit(:gone) end)) == :gone
      assert_received {:span, %{status: :error, error: "** (exit) :gone"}}

      assert Context.current() == nil
    end

    test "the enclosing context is restored after a child fails", %{sink: sink} do
      Cupel.trace("root", [sink: sink], fn ->
        root = Context.current()
        assert_raise RuntimeError, fn -> Cupel.span("c", [sink: sink], fn -> raise "x" end) end
        assert Context.current() == root
      end)
    end
  end

  # TC-1.6.4
  test "a Task attached to a captured context emits a child span of the caller", %{sink: sink} do
    assert Context.current() == nil

    Cupel.trace("root", [sink: sink, scope: "s1", instance: :inst_x], fn ->
      ctx = Context.current()
      assert %Context{scope: "s1", instance: :inst_x} = ctx

      Task.async(fn ->
        Context.attach(ctx)
        Cupel.span("in_task", [sink: sink], fn -> :ok end)
      end)
      |> Task.await()
    end)

    [in_task, root] = collect(2)
    assert in_task.trace_id == root.trace_id
    assert in_task.parent_span_id == root.span_id
    assert in_task.scope == "s1"

    Context.attach(root_ctx(root))
    assert %Context{span_id: id} = Context.current()
    assert id == root.span_id
    Context.attach(nil)
    assert Context.current() == nil
  end

  test "attach/1 refuses something that is not a context" do
    assert Context.attach(:nope) == {:error, :invalid_context}
    assert Context.current() == nil
  end

  defp root_ctx(span),
    do: %Context{trace_id: span.trace_id, span_id: span.span_id, scope: nil, instance: Cupel}

  # TC-1.6.5
  test "annotate/1 fills the innermost span and is a no-op outside one", %{sink: sink} do
    Cupel.trace("r", [sink: sink], fn ->
      Cupel.span("llm", [sink: sink, kind: :llm], fn ->
        Cupel.annotate(model: "m1", input_tokens: 10, output_tokens: 3, temperature: 0.2)
      end)
    end)

    [llm, root] = collect(2)
    assert llm.model == "m1"
    assert llm.input_tokens == 10
    assert llm.output_tokens == 3
    assert llm.attributes == %{"temperature" => 0.2}
    assert root.model == nil

    assert Cupel.annotate(model: "m1") == :ok
    refute_received {:span, _}
  end

  test "annotate/1 takes a map and the later value wins", %{sink: sink} do
    Cupel.trace("r", [sink: sink, model: "from_opts"], fn ->
      Cupel.annotate(%{output: "first"})

      Cupel.annotate(%{
        "output" => "ignored-string-key",
        output: "second",
        cost: Decimal.new("0.1")
      })
    end)

    assert_received {:span, span}
    assert span.model == "from_opts"
    assert span.output == "second"
    assert Decimal.equal?(span.cost, "0.1")
    assert span.attributes == %{"output" => "ignored-string-key"}
  end

  # #14: a client that returns {:error, reason} marks its span failed without raising.
  describe "annotate/1 and the outcome" do
    defp outcome(sink, fun) do
      result = Cupel.trace("r", [sink: sink], fun)
      assert_received {:span, span}
      {result, span}
    end

    test ":error fails the span and leaves the return value alone", %{sink: sink} do
      {result, span} =
        outcome(sink, fn ->
          Cupel.annotate(error: "rate limited", http_status: 429)
          {:error, :rate_limited}
        end)

      assert result == {:error, :rate_limited}
      assert {span.status, span.error} == {:error, "rate limited"}
      assert span.attributes == %{"http_status" => 429}
      assert {:ok, %{status: :error, error: "rate limited"}} = Cupel.Span.to_row(span)

      {_, span} = outcome(sink, fn -> Cupel.annotate(%{error: {:http, 500}}) end)
      assert {span.status, span.error} == {:error, "{:http, 500}"}
    end

    test ":status alone fails the span, and :ok clears an earlier failure", %{sink: sink} do
      {_, span} = outcome(sink, fn -> Cupel.annotate(status: :error) end)
      assert {span.status, span.error} == {:error, nil}

      {_, span} =
        outcome(sink, fn ->
          Cupel.annotate(error: "first try")
          Cupel.annotate(status: :ok, model: "m1")
        end)

      assert {span.status, span.error, span.model} == {:ok, nil, "m1"}

      {_, span} =
        outcome(sink, fn ->
          Cupel.annotate(error: "kept")
          Cupel.annotate(status: :error, error: nil)
        end)

      assert {span.status, span.error} == {:error, "kept"}
    end

    test ":error wins over status: :ok in either order", %{sink: sink} do
      for fields <- [[status: :ok, error: "e"], [error: "e", status: :ok]] do
        {_, span} = outcome(sink, fn -> Cupel.annotate(fields) end)
        assert {span.status, span.error} == {:error, "e"}
      end
    end

    test "another :status, and string keys, are attributes", %{sink: sink} do
      {_, span} =
        outcome(sink, fn -> Cupel.annotate(%{:status => 429, "error" => "text"}) end)

      assert {span.status, span.error} == {:ok, nil}
      assert span.attributes == %{"status" => 429, "error" => "text"}

      {_, span} = outcome(sink, fn -> Cupel.annotate(status: nil, error: nil) end)
      assert {span.status, span.error, span.attributes} == {:ok, nil, %{}}
    end

    test "a :status that is not an outcome is kept beside an :error", %{sink: sink} do
      {_, span} = outcome(sink, fn -> Cupel.annotate(error: "rate limited", status: 429) end)
      assert {span.status, span.error} == {:error, "rate limited"}
      assert span.attributes == %{"status" => 429}
    end

    test "record_llm_call/1 reads :status and :error the same way", %{sink: sink} do
      for {fields, expected} <- [
            {[status: :error], {:error, nil, %{}}},
            {[status: :ok], {:ok, nil, %{}}},
            {[status: :ok, error: "e"], {:error, "e", %{}}},
            {[status: 429, error: "e"], {:error, "e", %{"status" => 429}}}
          ] do
        :ok = Cupel.record_llm_call([model: "m", sink: sink] ++ fields)
        assert_received {:span, span}
        assert {span.status, span.error, span.attributes} == expected
      end
    end

    test "a raise is recorded over what was annotated", %{sink: sink} do
      for fields <- [[status: :ok], [error: "annotated"]] do
        assert_raise ArgumentError, fn ->
          Cupel.trace("r", [sink: sink], fn ->
            Cupel.annotate(fields)
            raise ArgumentError, "boom"
          end)
        end

        assert_received {:span, span}
        assert span.status == :error
        assert span.error =~ "ArgumentError"
        assert Map.has_key?(span.attributes, "exception.stacktrace")
      end
    end
  end

  test "annotate/1 and record_llm_call/1 set the prompt-cache tokens", %{sink: sink} do
    counts = [cache_read_tokens: 50_000, cache_write_tokens: 7]

    Cupel.trace("r", [sink: sink], fn -> Cupel.annotate(counts) end)
    assert_received {:span, span}
    assert {span.cache_read_tokens, span.cache_write_tokens} == {50_000, 7}

    :ok = Cupel.record_llm_call([model: "m", sink: sink] ++ counts)
    assert_received {:span, span}
    assert {span.cache_read_tokens, span.cache_write_tokens} == {50_000, 7}
    assert span.attributes == %{}
  end

  test "annotate/1 on an attached context without an open span sends nothing", %{sink: sink} do
    Context.attach(%Context{trace_id: "t", span_id: "s", scope: nil, instance: Cupel})
    assert Cupel.annotate(model: "m") == :ok
    Context.attach(nil)
    refute_received {:span, _}
    _ = sink
  end

  # TC-1.6.6
  test "record_llm_call/1 sends an llm span, and refuses one without a model", %{sink: sink} do
    Cupel.trace("r", [sink: sink], fn ->
      Cupel.record_llm_call(%{
        model: "m1",
        provider: "anthropic",
        input_tokens: 5,
        output_tokens: 7,
        duration_us: 1200,
        sink: sink
      })
    end)

    [llm, root] = collect(2)
    assert llm.parent_span_id == root.span_id
    assert llm.trace_id == root.trace_id
    assert llm.kind == :llm

    assert {llm.model, llm.provider, llm.input_tokens, llm.output_tokens} ==
             {"m1", "anthropic", 5, 7}

    assert llm.duration_us == 1200
    assert llm.status == :ok
    assert DateTime.diff(DateTime.utc_now(), llm.started_at, :microsecond) >= 1200
    assert {:ok, _} = Cupel.Span.to_row(llm)

    assert Cupel.record_llm_call(%{input_tokens: 5, sink: sink}) == {:error, {:missing, :model}}
    refute_received {:span, _}
  end

  test "record_llm_call/1 outside a trace starts one, and records an error", %{sink: sink} do
    at = ~U[2026-11-12 10:00:00.000000Z]

    assert Cupel.record_llm_call(
             model: "m1",
             error: "rate limited",
             started_at: at,
             name: "chat",
             scope: "t1",
             seed: 7,
             sink: sink
           ) == :ok

    assert_received {:span, span}
    assert span.parent_span_id == nil
    assert span.trace_id =~ ~r/^[0-9a-f]{32}$/
    assert span.status == :error
    assert span.error == "rate limited"
    assert span.started_at == at
    assert span.duration_us == 0
    assert span.name == "chat"
    assert span.scope == "t1"
    assert span.attributes == %{"seed" => 7}
  end

  test "record_llm_call/1 never raises on odd input", %{sink: sink} do
    assert Cupel.record_llm_call(%{model: "m", duration_us: "slow", sink: sink}) == :ok
    assert_received {:span, %{duration_us: 0}}
    assert Cupel.record_llm_call(%{model: "m", error: {:http, 429}, sink: sink}) == :ok
    assert_received {:span, %{status: :error, error: "{:http, 429}"}}
    assert Cupel.record_llm_call(:nonsense) == {:error, {:missing, :model}}
  end

  test "a sink that raises never reaches the caller" do
    bad = fn _ -> raise "sink down" end
    assert Cupel.trace("t", [sink: bad], fn -> :v end) == :v
    assert Cupel.record_llm_call(%{model: "m", sink: bad}) == :ok
  end

  # TC-1.6.7
  # No test starts an instance under the default name Cupel, so neither its config nor its
  # writer exists here: design principle 6, the span is dropped and the call returns.
  test "the default sink with no instance started never raises" do
    assert Cupel.Config.fetch(Cupel) == :error
    refute Process.whereis(Cupel.Writer)
    assert Cupel.trace("t", [], fn -> :v end) == :v
    assert Cupel.span("s", [], fn -> :w end) == :w
    assert Cupel.record_llm_call(%{model: "m1"}) == :ok
  end

  # TC-1.6.8
  test "scope inheritance, and two concurrent scoped traces never cross", %{sink: sink} do
    tasks =
      for s <- ["a", "b"] do
        Task.async(fn ->
          Cupel.trace("r", [sink: sink, scope: s], fn ->
            Enum.each(1..50, fn _ -> Cupel.span("c", [sink: sink], fn -> :ok end) end)
          end)
        end)
      end

    Task.await_many(tasks)
    spans = collect(102)

    for {_trace, group} <- Enum.group_by(spans, & &1.trace_id) do
      [root] = Enum.filter(group, &is_nil(&1.parent_span_id))
      assert length(group) == 51
      assert Enum.all?(group, &(&1.scope == root.scope))
    end

    Cupel.trace("r", [sink: sink, scope: "a"], fn ->
      Cupel.span("x", [sink: sink, scope: "override"], fn -> :ok end)
    end)

    [x, _root] = collect(2)
    assert x.scope == "override"

    Cupel.trace("r", [sink: sink], fn -> Cupel.span("y", [sink: sink], fn -> :ok end) end)
    [y, _] = collect(2)
    assert y.scope == nil
  end

  describe "a given :scope that is not a string" do
    setup do
      inst = :"cupel_scope_#{System.unique_integer([:positive])}"
      test = self()
      id = {__MODULE__, inst}

      :telemetry.attach(
        id,
        [:cupel, :internal_error],
        fn _, _, metadata, _ ->
          if metadata.name == inst, do: send(test, {:internal_error, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      %{inst: inst}
    end

    test "an integer or an atom is stored as its string", %{sink: sink, inst: inst} do
      Cupel.trace("r", [sink: sink, scope: 42, instance: inst], fn ->
        Cupel.span("c", [sink: sink, scope: :tenant_7], fn -> :ok end)
        Cupel.record_llm_call(%{model: "m", scope: 9, sink: sink})
      end)

      [c, llm, root] = collect(3)
      assert root.scope == "42"
      assert c.scope == "tenant_7"
      assert llm.scope == "9"
      refute_received {:internal_error, _}
    end

    test "any other value drops the span with an internal error, never the parent's scope",
         %{sink: sink, inst: inst} do
      Cupel.trace("r", [sink: sink, scope: "3", instance: inst], fn ->
        for bad <- [%{id: 1}, [1], 1.5, true, false, {:t, 1}] do
          assert Cupel.span("x", [sink: sink, scope: bad], fn -> {:ran, bad} end) == {:ran, bad}
          assert_received {:internal_error, %{function: :span, reason: reason}}
          assert reason =~ "scope"

          assert Cupel.record_llm_call(%{model: "m", scope: bad, sink: sink}) == :ok
          assert_received {:internal_error, %{function: :record_llm_call, reason: reason}}
          assert reason =~ "scope"
        end
      end)

      assert [%{name: "r", scope: "3"}] = collect(1)
      refute_received {:span, _}

      assert Cupel.trace("r", [sink: sink, scope: %{}, instance: inst], fn -> :v end) == :v
      assert_received {:internal_error, %{function: :trace, reason: reason}}
      assert reason =~ "scope"
      refute_received {:span, _}
    end

    # Review #6 lean-review: the refused span's children must not fall back to the
    # enclosing span's scope either, in this process or one the context is attached to.
    test "everything under a span refused for its scope is dropped too",
         %{sink: sink, inst: inst} do
      Cupel.trace("r", [sink: sink, scope: "3", instance: inst], fn ->
        Cupel.span("x", [sink: sink, scope: %{id: 7}], fn ->
          assert_received {:internal_error, %{function: :span}}
          assert %Cupel.Context{dropped: true} = ctx = Cupel.Context.current()
          assert Cupel.span("inner", [sink: sink], fn -> :inner end) == :inner
          assert Cupel.record_llm_call(%{model: "m", input: "tenant 7", sink: sink}) == :ok

          task =
            Task.async(fn ->
              Cupel.Context.attach(ctx)
              Cupel.span("in task", [sink: sink], fn -> :ok end)
            end)

          Task.await(task)
        end)

        Cupel.span("after", [sink: sink], fn -> :ok end)
      end)

      assert [%{name: "after", scope: "3"}, %{name: "r", scope: "3"}] =
               2 |> collect() |> Enum.sort_by(& &1.name)

      refute_received {:span, _}
      refute_received {:internal_error, _}
    end
  end

  # A started instance whose writer is suspended, so the spans the default sink casts stay
  # in its mailbox. The instance must be started: the default sink redacts with the
  # instance's configuration and sends nothing without one (gap analysis G2).
  defp suspended_instance do
    inst = :"cupel_#{System.unique_integer([:positive])}"

    LogCapture.capture_log(fn ->
      start_supervised!({Cupel, repo: Cupel.Test.Repo, name: inst})
    end)

    writer = Cupel.Fixtures.await_work_tree(inst)
    :ok = :sys.suspend(writer)
    on_exit(fn -> if Process.alive?(writer), do: :sys.resume(writer) end)
    {inst, writer}
  end

  defp cast_names(writer) do
    {:messages, messages} = Process.info(writer, :messages)
    for {:"$gen_cast", {:span, span, _size}} <- messages, do: span.name
  end

  test "an :instance of true or false is ignored like nil" do
    {inst, writer} = suspended_instance()

    Cupel.trace("r", [instance: inst], fn ->
      Cupel.span("t", [instance: true], fn -> :ok end)
      Cupel.record_llm_call(%{model: "m1", instance: false})
    end)

    assert Enum.sort(cast_names(writer)) == ["llm", "r", "t"]
  end

  # TC-1.6.9
  test "the default sink reaches the named instance's writer, from nested calls too" do
    {inst, writer} = suspended_instance()

    Cupel.trace("t", [instance: inst], fn -> :ok end)
    Cupel.record_llm_call(%{model: "m1", instance: inst})

    Cupel.trace("r", [instance: inst], fn ->
      Cupel.span("c", [], fn -> :ok end)
      Cupel.record_llm_call(%{model: "m1"})
    end)

    assert Enum.sort(cast_names(writer)) == Enum.sort(["t", "llm", "c", "llm", "r"])
  end
end
