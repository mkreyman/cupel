defmodule Cupel.CrashIsolationTest do
  use Cupel.DataCase, async: true

  import Cupel.Test.LogCapture

  alias Cupel.Guardian
  alias Cupel.Writer
  alias Ecto.Adapters.SQL.Sandbox

  @tree_events [[:cupel, :tree, :down], [:cupel, :tree, :up], [:cupel, :writer, :dropped]]

  # Forwards `events` whose metadata name is `name` to the test.
  defp forward(events, name) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, metadata, _ ->
        if metadata[:name] == name, do: send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The Guardian's :send_after seam: tells the test instead of starting a timer.
  defp capture_send_after do
    test = self()

    fn _pid, msg, delay ->
      send(test, {:scheduled, msg, delay})
      make_ref()
    end
  end

  # Spins (no sleep) until `name` is registered to a pid other than `old`.
  defp await_registered(name, old) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ ->
        :erlang.yield()
        await_registered(name, old)
    end
  end

  # Kills the instance's writer until its work tree passes its intensity (3 in 5 s), waiting
  # for each re-registration so every kill hits a running writer.
  defp storm(name) do
    writer = Module.concat(name, "Writer")

    Enum.reduce(1..4, await_work_tree(name), fn i, pid ->
      Process.exit(pid, :kill)
      if i < 4, do: await_registered(writer, pid), else: nil
    end)
  end

  # The last {:scheduled, {:stable, ref}, _} the test has received.
  defp last_stable(last \\ nil) do
    receive do
      {:scheduled, {:stable, _} = msg, _} -> last_stable(msg)
    after
      0 -> last
    end
  end

  defp boom_spec,
    do: %{
      id: :boom,
      start: {Kernel, :apply, [fn -> {:error, :boom} end, []]},
      restart: :temporary
    }

  # TC-1.18.1
  test "child_spec is a transient supervisor keyed by instance name; a Guardian crash leaves one work tree" do
    name = unique_name()
    opts = [repo: Repo, name: name, redactors: [Cupel.Redactor.DropKeys]]

    assert %{id: {Cupel, ^name}, type: :supervisor, restart: :transient} = Cupel.child_spec(opts)

    start_supervised!({Cupel, opts})
    await_work_tree(name)

    # which_children lists the last started first.
    work_sup = Module.concat(name, "WorkSupervisor")

    assert [{Guardian, _, :worker, _}, {^work_sup, _, :supervisor, [DynamicSupervisor]}] =
             Supervisor.which_children(name)

    guardian_name = Module.concat(name, "Guardian")
    old_guardian = Process.whereis(guardian_name)
    old_writer = Process.whereis(Module.concat(name, "Writer"))

    Process.exit(old_guardian, :kill)
    guardian = await_registered(guardian_name, old_guardian)
    writer = await_work_tree(name)

    assert %{active: 1, supervisors: 1} = DynamicSupervisor.count_children(work_sup)
    assert is_pid(writer) and writer != old_writer
    tree = Process.whereis(Module.concat(name, "WorkTree"))

    # Stale refs are ignored.
    send(guardian, {:restart, make_ref()})
    send(guardian, {:stable, make_ref()})
    _ = :sys.get_state(guardian)

    assert Process.whereis(guardian_name) == guardian
    assert %{active: 1} = DynamicSupervisor.count_children(work_sup)
    assert Process.whereis(Module.concat(name, "WorkTree")) == tree
  end

  # TC-1.18.2
  test "a restart storm takes the work tree down, the host keeps running, the Guardian brings it back on schedule" do
    name = unique_name()
    writer = Module.concat(name, "Writer")

    cupel =
      {Cupel,
       repo: Repo,
       name: name,
       redactors: [Cupel.Redactor.DropKeys],
       restart_send_after: capture_send_after(),
       restart_rand: fn n -> n end}

    host =
      start_supervised!(%{
        id: :host,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[cupel, {Agent, fn -> :host end}], [strategy: :rest_for_one, max_restarts: 3]]}
      })

    host_children = Supervisor.which_children(host)
    agent = Enum.find_value(host_children, fn {id, pid, _, _} -> id == Agent && pid end)
    guardian = Process.whereis(Module.concat(name, "Guardian"))
    forward(@tree_events, name)

    log =
      capture_log(fn ->
        storm(name)
        assert_receive {:event, [:cupel, :tree, :down], %{attempt: 1, delay_ms: 1_000}, _}, 1_000
      end)

    # Logs from other async tests can land in the capture; none may name this instance.
    refute log =~ ~r/\b#{name}\b/

    assert Supervisor.which_children(host) == host_children
    assert Process.alive?(agent)

    sink = &enqueue(&1, server: writer, instance: name)
    assert Cupel.trace("t", [sink: sink], fn -> :ok end) == :ok
    assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1}, %{reason: :not_running}}

    assert_receive {:scheduled, {:restart, _} = restart, 1_000}, 1_000
    send(guardian, restart)
    await_work_tree(name)

    capture_log(fn -> storm(name) end)
    assert_receive {:event, [:cupel, :tree, :down], %{attempt: 2, delay_ms: 2_000}, _}, 1_000
    assert_receive {:scheduled, {:restart, _} = restart2, 2_000}, 1_000
    send(guardian, restart2)
    pid = await_work_tree(name)

    send(guardian, last_stable())
    _ = :sys.get_state(guardian)
    assert_receive {:event, [:cupel, :tree, :up], %{after_attempts: 2}, %{name: ^name}}

    Sandbox.allow(Repo, self(), pid)
    span = span(%{})
    assert enqueue(span, server: writer, instance: name) == :ok
    assert Writer.flush(writer) == :ok

    assert {:ok, %{spans: [stored]}} =
             Cupel.Store.get_trace(span.trace_id, config: config(name: name))

    assert stored.span_id == span.span_id

    assert Supervisor.which_children(host) == host_children
  end

  # TC-1.18.3
  test "a work tree that fails to start counts as a give-up" do
    name = unique_name()
    cfg = config(name: name)
    start_supervised!({DynamicSupervisor, name: Module.concat(name, "WorkSupervisor")})
    forward(@tree_events, name)

    guardian =
      start_supervised!(
        {Guardian, config: cfg, work_tree_spec: boom_spec(), send_after: capture_send_after()}
      )

    assert_receive {:scheduled, {:restart, _} = restart, _}, 1_000
    send(guardian, restart)
    assert_receive {:scheduled, {:restart, _}, _}, 1_000

    assert Process.alive?(guardian)
    assert_receive {:event, [:cupel, :tree, :down], %{attempt: 1}, %{reason: :boom}}, 1_000
    assert_receive {:event, [:cupel, :tree, :down], %{attempt: 2}, %{reason: :boom}}, 1_000
  end

  # TC-1.18.5
  test "a :rand seam that raises is rescued: one internal_error, the same Guardian, a restart still scheduled" do
    name = unique_name()
    cfg = config(name: name)
    start_supervised!({DynamicSupervisor, name: Module.concat(name, "WorkSupervisor")})
    forward([[:cupel, :internal_error]], name)

    start_supervised!(
      {Guardian,
       config: cfg,
       work_tree_spec: boom_spec(),
       send_after: capture_send_after(),
       rand: fn _ -> raise "rand bug" end}
    )

    g = Process.whereis(Module.concat(name, "Guardian"))
    assert_receive {:scheduled, {:restart, _}, delay}, 1_000

    assert_receive {:event, [:cupel, :internal_error], %{count: 1},
                    %{function: :restart_delay, kind: :error, reason: reason}},
                   1_000

    # The shape only, never the message (gap analysis G2).
    assert reason == "RuntimeError"
    refute_received {:event, [:cupel, :internal_error], _, _}
    assert Process.whereis(Module.concat(name, "Guardian")) == g
    assert Process.alive?(g)
    assert delay == 300_000
  end

  test "a :send_after seam that raises still leaves a restart pending" do
    name = unique_name()
    start_supervised!({DynamicSupervisor, name: Module.concat(name, "WorkSupervisor")})
    forward([[:cupel, :internal_error]], name)

    g =
      start_supervised!(
        {Guardian,
         config: config(name: name, restart_backoff_max_ms: 600_000),
         work_tree_spec: boom_spec(),
         send_after: fn _, _, _ -> raise "send_after bug" end}
      )

    assert_receive {:event, [:cupel, :internal_error], _, %{function: :send_after}}, 1_000
    state = :sys.get_state(g)
    assert is_reference(state.ref)
    assert state.attempt == 1
  end

  describe "the rescue boundary (TC-1.18.4)" do
    setup do
      test = self()
      id = {__MODULE__, make_ref()}

      # Telemetry runs the handler in the emitting process: this test's own calls only.
      :telemetry.attach(
        id,
        [:cupel, :internal_error],
        fn _, measurements, metadata, _ ->
          if self() == test, do: send(test, {:internal_error, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "a fault in Cupel's bookkeeping is swallowed; the host's own raise is not" do
      sink = fn _ -> raise "sink bug" end
      assert Cupel.span("s", [sink: sink], fn -> 42 end) == 42

      assert_receive {:internal_error, %{count: 1},
                      %{function: :span, name: Cupel, kind: :error, reason: reason}}

      # The shape only, never the message (gap analysis G2).
      assert reason == "RuntimeError"

      Cupel.span("s", [sink: fn _ -> :ok end], fn ->
        assert Cupel.annotate(:not_a_map) == :ok
      end)

      assert_receive {:internal_error, %{count: 1}, %{function: :annotate, name: Cupel}}

      {exception, stacktrace} =
        try do
          Cupel.span("s", [sink: fn _ -> :ok end], fn -> raise ArgumentError, "host" end)
        rescue
          e -> {e, __STACKTRACE__}
        end

      assert %ArgumentError{message: "host"} = exception
      assert [{__MODULE__, fun, 0, _} | _] = stacktrace
      assert Atom.to_string(fun) =~ "-test the rescue boundary"
      refute_received {:internal_error, _, _}
    end

    test "trace/3, record_llm_call/1 and Writer.enqueue/2 report their own faults" do
      throwing = fn _ -> throw(:sink_bug) end

      assert Cupel.trace("t", [sink: throwing, instance: :inst_a], fn -> :v end) == :v
      assert_receive {:internal_error, _, %{function: :trace, name: :inst_a, kind: :throw}}

      assert Cupel.record_llm_call(model: "m", sink: throwing) == :ok
      assert_receive {:internal_error, _, %{function: :record_llm_call, name: Cupel}}

      assert Writer.enqueue(span(%{}), server: {:via, :no_such_registry, :x}, instance: :inst_b) ==
               :ok

      assert_receive {:internal_error, _, %{function: :enqueue, name: :inst_b}}
    end
  end

  # Starts a writer under a unique name with an insert_fun that reports to the test and
  # timers captured, so nothing is flushed unless the test asks.
  defp start_writer(config_opts) do
    name = unique_name()
    writer = Module.concat(name, "Writer")
    task_sup = Module.concat(name, "TaskSupervisor")
    test = self()
    start_supervised!({Task.Supervisor, name: task_sup})

    config = config([name: name] ++ config_opts)
    Process.put({:writer_config, writer}, config)

    start_supervised!(
      {Writer,
       config: config,
       name: writer,
       task_supervisor: task_sup,
       insert_fun: fn spans, _ ->
         send(test, {:inserted, spans})
         {:ok, %{inserted: length(spans), invalid: 0}}
       end,
       send_after: fn _, _, _ -> make_ref() end}
    )

    forward([[:cupel, :writer, :dropped]], name)
    {name, writer}
  end

  # Writer.enqueue/2 with the started writer's config, so its redactors run in this process
  # as they do under an instance's default sink (gap analysis G2). Other servers fall back
  # to the instance's stored configuration.
  defp enqueue(span, opts) do
    case Process.get({:writer_config, opts[:server]}) do
      nil -> Writer.enqueue(span, opts)
      config -> Writer.enqueue(span, Keyword.put_new(opts, :config, config))
    end
  end

  # TC-1.18.6. The gate counts the bytes sent to the writer and not yet taken in, by
  # :erlang.external_size/1 (hardening #11 item 9).
  test "enqueue refuses an oversized span and a writer over its byte bound" do
    {name, writer} = start_writer(max_field_bytes: 10_000_000)
    pid = Process.whereis(writer)

    :ok = :sys.suspend(pid)
    big = span(%{input: String.duplicate("a", 2_000_000)})
    assert enqueue(big, server: writer, instance: name, max_span_bytes: 1_048_576) == :ok
    assert_receive {:event, _, %{count: 1}, %{reason: :too_large}}
    assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)

    # About 100 KB each in the suspended writer's mailbox.
    for _ <- 1..3 do
      assert enqueue(span(%{input: Enum.to_list(1_000..21_000)}),
               server: writer,
               instance: name
             ) ==
               :ok
    end

    refute_received {:event, _, _, %{reason: :overloaded}}

    assert enqueue(span(%{}), server: writer, instance: name, max_writer_bytes: 200_000) ==
             :ok

    assert_receive {:event, _, %{count: 1}, %{reason: :overloaded}}
    :ok = :sys.resume(pid)
    assert %{buffered: 3} = Writer.stats(writer)
  end

  # Design principle 6: large string inputs are off-heap refc binaries, which
  # Process.info(:memory) does not count, so the writer bounds its buffer by bytes it counts.
  test "the buffer drops its oldest spans past max_writer_bytes, large binaries included" do
    {name, writer} = start_writer(max_field_bytes: 10_000_000, max_writer_bytes: 1_000_000)
    pid = Process.whereis(writer)

    big = fn i -> span(%{name: "big#{i}", input: String.duplicate("x", 300_000)}) end

    for i <- 1..3, do: enqueue(big.(i), server: writer, instance: name)
    assert %{buffered: 3} = Writer.stats(writer)
    refute_received {:event, _, _, %{reason: :buffer_full}}

    # 900 KB is buffered, yet the writer's own memory stays far below the bound.
    assert {:memory, memory} = Process.info(pid, :memory)
    assert memory < 1_000_000

    enqueue(big.(4), server: writer, instance: name)
    assert %{buffered: 3} = Writer.stats(writer)
    assert_receive {:event, _, %{count: 1}, %{reason: :buffer_full}}

    # The oldest went; sending the rest empties the count, so the next spans fit again.
    assert Writer.flush(writer) == :ok
    assert_receive {:inserted, sent}
    assert Enum.map(sent, & &1.name) == ["big2", "big3", "big4"]

    for i <- 5..7, do: enqueue(big.(i), server: writer, instance: name)
    assert %{buffered: 3} = Writer.stats(writer)
    refute_received {:event, _, _, %{reason: :buffer_full}}

    # One span past the whole bound could never fit: the caller drops it as too large, and
    # the buffer keeps what it holds.
    enqueue(
      span(%{name: "huge", input: String.duplicate("y", 1_100_000)}),
      server: writer,
      instance: name,
      max_span_bytes: 2_000_000
    )

    assert_receive {:event, _, %{count: 1}, %{reason: :too_large}}
    assert %{buffered: 3} = Writer.stats(writer)
    refute_received {:event, _, _, %{reason: :buffer_full}}
  end

  # TC-1.18.7
  test "truncation runs after redaction" do
    {_name, writer} =
      start_writer(max_field_bytes: 1_024, redactors: [{Cupel.Redactor.DropKeys, keys: ["ssn"]}])

    notes = String.duplicate("n", 5_000)
    a = span(%{input: %{"ssn" => "123-45-6789", "notes" => notes}})
    # A two-byte character at bytes 1_023..1_024 straddles the cut.
    text = String.duplicate("a", 1_023) <> "é" <> String.duplicate("b", 3_975)
    b = span(%{input: text})

    enqueue(a, server: writer)
    enqueue(b, server: writer)
    assert Writer.flush(writer) == :ok
    assert_receive {:inserted, [stored_a, stored_b]}

    assert %{"cupel.truncated" => true, "bytes" => bytes, "head" => head_a} = stored_a.input
    # Measured on the redacted value: the ssn was gone before the size was taken.
    assert bytes == :erlang.external_size(%{"notes" => notes})
    refute head_a =~ "123-45-6789"
    assert byte_size(head_a) == 1_024

    assert %{"cupel.truncated" => true, "bytes" => 5_000, "head" => head_b} = stored_b.input
    assert byte_size(text) == 5_000
    assert String.valid?(head_b)
    assert byte_size(head_b) == 1_023
  end

  defmodule Message do
    @moduledoc false
    defstruct [:role, :content]
  end

  # Review #6 finding 7: a value a redactor passed through unchanged (a struct, a tuple)
  # gets a marker without a head, so its content never reaches storage.
  test "an oversized struct or tuple is truncated without a head" do
    {_name, masked} =
      start_writer(
        max_field_bytes: 1_024,
        redactors: [{Cupel.Redactor.Mask, patterns: [~r/\d{3}-\d{2}-\d{4}/]}]
      )

    messages = [
      %Message{role: "user", content: "SSN 123-45-6789 " <> String.duplicate("x", 2_000)}
    ]

    enqueue(span(%{input: messages}), server: masked)
    assert Writer.flush(masked) == :ok
    assert_receive {:inserted, [stored]}

    assert stored.input == %{
             "cupel.truncated" => true,
             "bytes" => :erlang.external_size(messages)
           }

    {_name, hashed} =
      start_writer(max_field_bytes: 1_024, redactors: [{Cupel.Redactor.HashContent, salt: "s"}])

    tuple = {:messages, ["SSN 123-45-6789 " <> String.duplicate("y", 2_000)]}
    # HashContent hashes attribute text too (gap analysis G1), so the oversized value here
    # is one it keeps: dates, inside a list that is not plain JSON.
    with_date = [%{"text" => "z"} | List.duplicate(~D[2026-01-01], 200)]
    enqueue(span(%{output: tuple, attributes: %{"d" => with_date}}), server: hashed)
    assert Writer.flush(hashed) == :ok
    assert_receive {:inserted, [stored]}
    assert %{"cupel.truncated" => true, "bytes" => _} = stored.output
    refute Map.has_key?(stored.output, "head")
    assert %{"cupel.truncated" => true} = stored.attributes
    refute Map.has_key?(stored.attributes, "head")
    refute inspect(stored) =~ "123-45-6789"
  end

  test "an oversized plain map gets the head of its redacted JSON" do
    {_name, writer} =
      start_writer(
        max_field_bytes: 1_024,
        redactors: [{Cupel.Redactor.Mask, patterns: [~r/\d{3}-\d{2}-\d{4}/]}]
      )

    input = [%{role: "user", content: "SSN 123-45-6789 " <> String.duplicate("x", 2_000)}]
    enqueue(span(%{input: input}), server: writer)
    assert Writer.flush(writer) == :ok
    assert_receive {:inserted, [stored]}

    masked = [%{role: "user", content: "SSN [REDACTED] " <> String.duplicate("x", 2_000)}]
    assert %{"cupel.truncated" => true, "head" => head} = stored.input
    assert head == binary_part(Jason.encode!(masked), 0, 1_024)
    refute head =~ "123-45-6789"
  end

  test "values within max_field_bytes and nil fields are stored as given" do
    {_name, writer} = start_writer(max_field_bytes: 1_024)
    s = span(%{input: "short", output: nil, attributes: %{"k" => "v"}})
    enqueue(s, server: writer)
    assert Writer.flush(writer) == :ok
    assert_receive {:inserted, [stored]}
    assert {stored.input, stored.output, stored.attributes} == {"short", nil, %{"k" => "v"}}
  end
end
