defmodule Cupel.WriterTest do
  use Cupel.DataCase, async: true

  alias Cupel.Test.LogCapture
  alias Cupel.Writer
  alias Ecto.Adapters.SQL.Sandbox

  @events [
    [:cupel, :writer, :flush],
    [:cupel, :writer, :dropped],
    [:cupel, :writer, :insert_error]
  ]

  # Starts a task supervisor and a writer under unique names. Timers are injected
  # (send_after records instead of scheduling), so no test waits on the clock.
  defp start_writer(opts) do
    {config_opts, opts} = Keyword.split(opts, Cupel.Config.keys())
    name = unique_name()
    writer = Module.concat(name, "Writer")
    task_sup = Module.concat(name, "TaskSupervisor")
    config = config([name: name, writer_flush_interval_ms: 60_000] ++ config_opts)
    Process.put({:writer_config, writer}, config)
    test = self()

    start_supervised!(Supervisor.child_spec({Task.Supervisor, name: task_sup}, id: task_sup))

    start_supervised!(
      {Writer,
       [
         config: config,
         name: writer,
         task_supervisor: task_sup,
         send_after: fn _pid, msg, ms ->
           send(test, {:scheduled, msg, ms})
           make_ref()
         end
       ] ++ opts}
    )

    attach(writer)
    writer
  end

  # Writer.enqueue/2 with the started writer's config, so its redactors run in this process
  # as they do under an instance's default sink (gap analysis G2). A server no test started
  # gets no config, as an instance never started has none.
  defp enqueue(span, opts) do
    case Process.get({:writer_config, opts[:server]}) do
      nil -> Writer.enqueue(span, opts)
      config -> Writer.enqueue(span, Keyword.put_new(opts, :config, config))
    end
  end

  defp attach(writer) do
    test = self()
    id = {__MODULE__, writer}

    :telemetry.attach_many(
      id,
      @events,
      fn event, measurements, metadata, _ ->
        if metadata[:writer] == writer, do: send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp reporting_insert do
    test = self()

    fn spans, _opts ->
      send(test, {:inserted, spans})
      {:ok, %{inserted: length(spans), invalid: 0}}
    end
  end

  # insert_fun answering from a list the test owns; the last answer repeats.
  defp scripted_insert(answers) do
    agent = start_supervised!(Supervisor.child_spec({Agent, fn -> answers end}, id: make_ref()))
    test = self()

    fun = fn spans, _opts ->
      answer =
        Agent.get_and_update(agent, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      send(test, {:attempt, spans})
      if answer == :ok, do: {:ok, %{inserted: length(spans), invalid: 0}}, else: answer
    end

    {fun, agent}
  end

  # TC-1.5.1
  describe "enqueue/2" do
    test "returns at once while the insert is blocked" do
      test = self()

      blocking = fn spans, _ ->
        send(test, {:blocked, self()})

        receive do
          :go -> {:ok, %{inserted: length(spans), invalid: 0}}
        end
      end

      writer =
        start_writer(insert_fun: blocking, writer_batch_size: 1, writer_insert_timeout_ms: 100)

      assert enqueue(span(%{}), server: writer) == :ok
      assert_receive {:blocked, task}, 1_000
      assert enqueue(span(%{}), server: writer) == :ok
      assert %{buffered: 1, in_flight: 1} = Writer.stats(writer)
      send(task, :go)
    end

    test "drops a span when the writer is not running" do
      attach(:no_such_writer)

      assert enqueue(span(%{}), server: :no_such_writer) == :ok

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :not_running, writer: :no_such_writer, name: Cupel}},
                     1_000
    end

    test "drops a span when the writer's mailbox is past max_queue" do
      writer = start_writer(insert_fun: reporting_insert())
      :sys.suspend(writer)

      for _ <- 1..6, do: assert(enqueue(span(%{}), server: writer, max_queue: 5) == :ok)
      refute_received {:event, _, _, %{reason: :overloaded}}

      assert enqueue(span(%{}), server: writer, max_queue: 5, instance: :mine) == :ok

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :overloaded, name: :mine}},
                     1_000

      :sys.resume(writer)
      assert %{buffered: 6} = Writer.stats(writer)
    end

    test "never raises, whatever it is given" do
      assert enqueue(span(%{}), server: self()) == :ok
      assert enqueue(:not_a_span, server: :nobody) == :ok
      assert enqueue(span(%{}), server: {:global, :nobody}) == :ok
    end
  end

  # TC-1.5.2
  describe "batches" do
    test "a full batch and a tick each produce one insert" do
      writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 3)

      spans = for i <- 1..3, do: span(%{name: "s#{i}"})
      Enum.each(spans, &enqueue(&1, server: writer))
      assert_receive {:inserted, three}, 1_000
      assert Enum.map(three, & &1.name) == ["s1", "s2", "s3"]

      assert_receive {:event, [:cupel, :writer, :flush], %{count: 3, invalid: 0, duration: d}, _},
                     1_000

      assert is_integer(d)

      enqueue(span(%{name: "s4"}), server: writer)
      _ = Writer.stats(writer)
      refute_received {:inserted, _}
      send(writer, :flush)
      assert_receive {:inserted, [%{name: "s4"}]}, 1_000
    end

    test "the first span into an empty buffer schedules the flush tick" do
      writer =
        start_writer(
          insert_fun: reporting_insert(),
          writer_batch_size: 3,
          writer_flush_interval_ms: 250
        )

      enqueue(span(%{}), server: writer)
      assert_receive {:scheduled, {:flush, ref}, 250}, 1_000
      enqueue(span(%{}), server: writer)
      _ = Writer.stats(writer)
      refute_received {:scheduled, {:flush, _}, _}

      send(writer, {:flush, ref})
      assert_receive {:inserted, [_, _]}, 1_000
    end

    test "a tick sends at most one batch" do
      writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 2)
      :sys.suspend(writer)
      for _ <- 1..5, do: enqueue(span(%{}), server: writer)
      :sys.resume(writer)

      assert_receive {:inserted, [_, _]}, 1_000
      assert_receive {:inserted, [_, _]}, 1_000
      assert %{buffered: 1} = Writer.stats(writer)
      send(writer, :flush)
      assert_receive {:inserted, [_]}, 1_000
    end
  end

  # TC-1.5.3
  describe "redaction" do
    test "spans are stored redacted and a failing redactor drops only its span" do
      writer =
        start_writer(
          redactors: [{Cupel.Redactor.Mask, patterns: [~r/secret/]}],
          insert_fun: &Cupel.Store.insert_all/2
        )

      Sandbox.allow(Repo, self(), Process.whereis(writer))

      %{span_id: id} = span = span(%{output: "a secret"})
      enqueue(span, server: writer)
      assert Writer.flush(writer) == :ok

      stored = Repo.get_by!(Cupel.Span, span_id: id)
      refute stored.output =~ "secret"

      failing = start_writer(redactors: [{Cupel.Test.RaisingRedactor, []}])
      enqueue(span(%{}), server: failing)
      assert %{buffered: 0} = Writer.stats(failing)

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :redactor_error, writer: ^failing}},
                     1_000
    end

    test "250 spans reach the database in three batches through the real store" do
      writer = start_writer(insert_fun: &Cupel.Store.insert_all/2)
      Sandbox.allow(Repo, self(), Process.whereis(writer))

      for _ <- 1..250, do: enqueue(span(%{}), server: writer)
      assert Writer.flush(writer) == :ok

      assert Repo.aggregate(Cupel.Span, :count) == 250

      counts =
        for _ <- 1..3 do
          assert_receive {:event, [:cupel, :writer, :flush], %{count: n}, _}, 1_000
          n
        end

      assert Enum.sort(counts) == [50, 100, 100]
      refute_received {:event, [:cupel, :writer, :flush], _, _}
    end

    test "a retried batch is not redacted again" do
      {insert, _agent} = scripted_insert([{:error, :unavailable}, :ok])

      writer =
        start_writer(
          redactors: [{Cupel.Redactor.HashContent, salt: "s"}],
          insert_fun: insert,
          writer_batch_size: 1
        )

      enqueue(span(%{output: "hello"}), server: writer)
      assert_receive {:attempt, [first]}, 1_000
      # A :retry that arrives while the insert still runs is ignored.
      wait_settled(writer)
      send(writer, :retry)
      assert_receive {:attempt, [second]}, 1_000
      assert first.output == second.output
    end
  end

  # TC-1.5.4
  describe "backoff" do
    test "failures back off 1 s doubling to 30 s and reset on success" do
      {insert, _agent} = scripted_insert(List.duplicate({:error, :unavailable}, 7) ++ [:ok])
      writer = start_writer(insert_fun: insert, writer_batch_size: 1, rand: & &1)

      enqueue(span(%{}), server: writer)

      backoffs =
        for _ <- 1..7 do
          assert_receive {:attempt, [_]}, 1_000
          %{backoff_ms: ms, buffered: 1, in_flight: 0} = wait_settled(writer)
          send(writer, :retry)
          ms
        end

      assert backoffs == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
      assert_receive {:attempt, [_]}, 1_000
      assert_receive {:event, [:cupel, :writer, :flush], %{count: 1}, _}, 1_000
      assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
    end

    # G6: every failed attempt is visible while it is being retried.
    test "each failed insert attempt emits insert_error with its attempt and backoff" do
      {insert, _agent} =
        scripted_insert([
          {:error, :unavailable},
          {:error, %Postgrex.Error{message: "row 123-45-6789"}},
          :ok
        ])

      writer = start_writer(insert_fun: insert, writer_batch_size: 1, rand: & &1)
      enqueue(span(%{}), server: writer)

      assert_receive {:attempt, [_]}, 1_000
      wait_settled(writer)

      assert_receive {:event, [:cupel, :writer, :insert_error], %{count: 1, duration: d},
                      %{writer: ^writer, reason: :unavailable, attempt: 1, backoff_ms: 1_000}},
                     1_000

      assert is_integer(d)
      send(writer, :retry)
      assert_receive {:attempt, [_]}, 1_000
      wait_settled(writer)

      assert_receive {:event, [:cupel, :writer, :insert_error], %{count: 1},
                      %{reason: Postgrex.Error, attempt: 2, backoff_ms: 2_000} = metadata},
                     1_000

      refute inspect(metadata) =~ "123-45-6789"
      send(writer, :retry)
      assert_receive {:event, [:cupel, :writer, :flush], %{count: 1}, _}, 1_000
      refute_received {:event, [:cupel, :writer, :insert_error], _, _}
    end

    test "a failure schedules the retry after the backoff delay" do
      {insert, _agent} = scripted_insert([{:error, :unavailable}, :ok])
      writer = start_writer(insert_fun: insert, writer_batch_size: 1, rand: & &1)

      enqueue(span(%{}), server: writer)
      assert_receive {:attempt, [_]}, 1_000
      assert_receive {:scheduled, {:retry, ref}, 1_000}, 1_000

      # A tick or a full batch while backing off does not jump the delay.
      send(writer, :flush)
      enqueue(span(%{}), server: writer)
      assert %{buffered: 2, in_flight: 0} = Writer.stats(writer)
      refute_received {:attempt, _}

      send(writer, {:retry, ref})
      assert_receive {:attempt, [_]}, 1_000
    end

    test "a raising insert is a failure and the batch goes back to the front" do
      LogCapture.capture_log(fn ->
        test = self()

        agent = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

        insert = fn spans, _ ->
          n = Agent.get_and_update(agent, &{&1, &1 + 1})
          send(test, {:attempt, Enum.map(spans, & &1.name)})
          if n == 0, do: raise("boom"), else: {:ok, %{inserted: length(spans), invalid: 0}}
        end

        writer = start_writer(insert_fun: insert, writer_batch_size: 2)
        :sys.suspend(writer)
        for i <- 1..3, do: enqueue(span(%{name: "s#{i}"}), server: writer)
        :sys.resume(writer)

        assert_receive {:attempt, ["s1", "s2"]}, 1_000
        assert %{buffered: 3, in_flight: 0, backoff_ms: ms} = wait_settled(writer)
        assert is_integer(ms)
        send(writer, :retry)
        assert_receive {:attempt, ["s1", "s2"]}, 1_000
      end)
    end

    test "an unexpected insert answer is a failure" do
      {insert, _agent} = scripted_insert([:weird, :ok])
      writer = start_writer(insert_fun: insert, writer_batch_size: 1)
      enqueue(span(%{}), server: writer)
      assert_receive {:attempt, _}, 1_000
      assert %{buffered: 1, backoff_ms: ms} = wait_settled(writer)
      assert is_integer(ms)
    end
  end

  # TC-1.5.5
  test "an insert that never replies counts as a failure" do
    test = self()

    insert = fn _spans, _ ->
      send(test, {:started, self()})
      Process.sleep(:infinity)
    end

    writer =
      start_writer(
        insert_fun: insert,
        writer_insert_timeout_ms: 1,
        rand: & &1,
        writer_batch_size: 5
      )

    enqueue(span(%{}), server: writer)
    send(writer, :flush)
    assert_receive {:started, task}, 1_000
    assert_receive {:scheduled, {:insert_deadline, ref}, 1}, 1_000
    Process.monitor(task)
    send(writer, {:insert_deadline, ref})
    assert_receive {:DOWN, _, :process, ^task, _}, 1_000

    assert Writer.stats(writer) == %{buffered: 1, in_flight: 0, backoff_ms: 1_000}
  end

  test "a stale deadline or a late reply is ignored" do
    writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 1)
    send(writer, {:insert_deadline, make_ref()})
    send(writer, {make_ref(), {:ok, %{inserted: 1, invalid: 0}}})
    send(writer, {:retry, make_ref()})
    send(writer, {:flush, make_ref()})
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
  end

  # Hardening #12 review 3: a batch whose insert outlives the deadline (a slow database, or
  # a refused row's bisection over a slow link) is retried in halves, so the writer always
  # gets a batch through that one insert can finish, and grows back after successes.
  test "a timed-out batch is retried in halves until one fits, then the size grows back" do
    test = self()

    # Inserts of more than 2 spans never answer; 2 or fewer succeed.
    insert = fn spans, _ ->
      send(test, {:attempt, length(spans)})

      if length(spans) > 2,
        do: Process.sleep(:infinity),
        else: {:ok, %{inserted: length(spans), invalid: 0}}
    end

    writer = start_writer(insert_fun: insert, writer_batch_size: 8, rand: & &1)
    :sys.suspend(writer)
    for _ <- 1..16, do: enqueue(span(%{}), server: writer)
    :sys.resume(writer)

    for size <- [8, 4] do
      assert_receive {:attempt, ^size}, 1_000
      assert_receive {:scheduled, {:insert_deadline, ref}, _}, 1_000
      send(writer, {:insert_deadline, ref})
      assert_receive {:scheduled, {:retry, retry}, _}, 1_000
      send(writer, {:retry, retry})
    end

    # 2 fits; each success doubles the batch again, up to writer_batch_size.
    assert_receive {:attempt, 2}, 1_000
    assert_receive {:attempt, 4}, 1_000
    assert_receive {:event, [:cupel, :writer, :flush], %{count: 2}, _}, 1_000
    assert %{in_flight: 4} = Writer.stats(writer)
  end

  # TC-1.5.6
  test "the buffer drops the oldest past its bound" do
    {insert, agent} = scripted_insert([{:error, :unavailable}])
    writer = start_writer(insert_fun: insert, writer_buffer_size: 5, writer_batch_size: 100)

    for i <- 1..8, do: enqueue(span(%{name: "s#{i}"}), server: writer)
    assert %{buffered: 5} = Writer.stats(writer)

    dropped =
      for _ <- 1..3 do
        assert_receive {:event, [:cupel, :writer, :dropped], %{count: n},
                        %{reason: :buffer_full}},
                       1_000

        n
      end

    assert Enum.sum(dropped) == 3

    Agent.update(agent, fn _ -> [:ok] end)
    send(writer, :retry)
    assert_receive {:attempt, spans}, 1_000
    assert Enum.map(spans, & &1.name) == ~w(s4 s5 s6 s7 s8)
  end

  test "a failed batch going back to a full buffer drops the oldest" do
    {insert, _agent} = scripted_insert([{:error, :unavailable}])
    writer = start_writer(insert_fun: insert, writer_buffer_size: 3, writer_batch_size: 2)

    :sys.suspend(writer)
    for i <- 1..2, do: enqueue(span(%{name: "s#{i}"}), server: writer)
    :sys.resume(writer)
    assert_receive {:attempt, _}, 1_000
    # While s1, s2 are in flight the buffer takes three more.
    for i <- 3..5, do: enqueue(span(%{name: "s#{i}"}), server: writer)
    assert %{buffered: 3, in_flight: 0} = wait_settled(writer)

    # The failure may settle before or after s3..s5 arrive; either way two spans go.
    assert sum_dropped(0) == 2
  end

  defp sum_dropped(acc) do
    receive do
      {:event, [:cupel, :writer, :dropped], %{count: n}, %{reason: :buffer_full}} ->
        sum_dropped(acc + n)
    after
      0 -> acc
    end
  end

  # TC-1.5.7
  test "stopping the writer flushes its buffer" do
    writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 100)
    enqueue(span(%{}), server: writer)
    enqueue(span(%{}), server: writer)
    _ = Writer.stats(writer)

    stop_supervised!(writer)
    assert_receive {:inserted, [_, _]}, 1_000
  end

  test "stopping drains in batches and gives up at the insert timeout" do
    writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 2)
    :sys.suspend(writer)
    for _ <- 1..3, do: enqueue(span(%{}), server: writer)
    # Resuming and stopping at once: the batch of 2 may already be in flight.
    :sys.resume(writer)
    stop_supervised!(writer)
    assert_receive {:inserted, first}, 1_000
    assert_receive {:inserted, second}, 1_000
    assert length(first) + length(second) == 3

    test = self()

    hanging = fn _, _ ->
      send(test, :hanging)
      Process.sleep(:infinity)
    end

    slow = start_writer(insert_fun: hanging, writer_insert_timeout_ms: 50)
    enqueue(span(%{}), server: slow)
    _ = Writer.stats(slow)
    stop_supervised!(slow)
    assert_received :hanging
  end

  # Review #6 finding 1: a pending backoff never keeps a shutdown or a flush from sending.
  describe "during a backoff" do
    setup do
      {insert, _agent} = scripted_insert([{:error, :unavailable}, :ok])
      writer = start_writer(insert_fun: insert, writer_batch_size: 100)
      enqueue(span(%{}), server: writer)
      enqueue(span(%{}), server: writer)
      send(writer, :flush)
      assert_receive {:attempt, [_, _]}, 1_000
      assert %{buffered: 2, backoff_ms: ms} = wait_settled(writer)
      assert is_integer(ms)
      assert_receive {:scheduled, {:retry, ref}, ^ms}, 1_000
      %{writer: writer, retry: ref}
    end

    test "a shutdown sends every buffered span", %{writer: writer} do
      stop_supervised!(writer)
      assert_receive {:attempt, [_, _]}, 1_000
    end

    test "flush/2 sends the buffer now and the old retry is stale", %{writer: w, retry: ref} do
      assert Writer.flush(w) == :ok
      assert_receive {:attempt, [_, _]}, 1_000
      assert Writer.stats(w) == %{buffered: 0, in_flight: 0, backoff_ms: nil}

      send(w, {:retry, ref})
      assert Writer.stats(w) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
      refute_received {:attempt, _}
    end

    test "the bare :flush message still waits for the backoff", %{writer: writer} do
      send(writer, :flush)
      assert %{buffered: 2, in_flight: 0} = Writer.stats(writer)
      refute_received {:attempt, _}
    end
  end

  # Review #6 lean-review: a flush that cancels the backoff clears backoff_ms with it, even
  # when its own insert is still running at the deadline.
  test "a flush that cancels a backoff reports no backoff while its insert runs" do
    test = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    insert = fn spans, _ ->
      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 ->
          {:error, :unavailable}

        _ ->
          send(test, {:blocked, self()})

          receive do
            :go -> {:ok, %{inserted: length(spans), invalid: 0}}
          end
      end
    end

    writer = start_writer(insert_fun: insert, writer_batch_size: 100)
    enqueue(span(%{}), server: writer)
    send(writer, :flush)
    assert %{backoff_ms: ms} = wait_settled(writer)
    assert is_integer(ms)

    assert Writer.flush(writer, 50) == {:error, :timeout}
    assert_receive {:blocked, task}, 1_000
    assert %{in_flight: 1, backoff_ms: nil} = Writer.stats(writer)

    send(task, :go)
    assert %{buffered: 0, in_flight: 0, backoff_ms: nil} = wait_settled(writer)
  end

  # Review #6 finding 4.
  test "flush/2 past its deadline leaves a healthy insert to finish" do
    test = self()

    blocking = fn spans, _ ->
      send(test, {:blocked, self()})

      receive do
        :go -> {:ok, %{inserted: length(spans), invalid: 0}}
      end
    end

    writer = start_writer(insert_fun: blocking, writer_batch_size: 1)
    enqueue(span(%{}), server: writer)
    assert_receive {:blocked, task}, 1_000

    assert Writer.flush(writer, 0) == {:error, :timeout}
    assert Process.alive?(task)
    assert %{in_flight: 1, backoff_ms: nil} = Writer.stats(writer)

    send(task, :go)
    assert_receive {:event, [:cupel, :writer, :flush], %{count: 1}, _}, 1_000
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
  end

  test "flush/2 with :infinity drains, and the insert timeout still bounds it" do
    writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 2)
    for _ <- 1..3, do: enqueue(span(%{}), server: writer)
    assert Writer.flush(writer, :infinity) == :ok
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}

    test = self()

    hanging = fn _, _ ->
      send(test, {:hanging, self()})
      Process.sleep(:infinity)
    end

    slow = start_writer(insert_fun: hanging, writer_insert_timeout_ms: 1, rand: & &1)
    enqueue(span(%{}), server: slow)
    assert Writer.flush(slow, :infinity) == :ok
    assert_received {:hanging, task}
    refute Process.alive?(task)
    assert Writer.stats(slow) == %{buffered: 1, in_flight: 0, backoff_ms: 1_000}
  end

  test "flush/1 drains the buffer and waits for an insert in flight" do
    writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 2)
    for _ <- 1..5, do: enqueue(span(%{}), server: writer)
    assert Writer.flush(writer) == :ok
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
    assert Writer.flush(:no_such_writer) == {:error, :not_running}
  end

  test "flush/1 stops at the first failure and keeps the batch" do
    {insert, _agent} = scripted_insert([{:error, :unavailable}])
    writer = start_writer(insert_fun: insert, writer_batch_size: 10)
    enqueue(span(%{}), server: writer)
    assert Writer.flush(writer) == :ok
    assert %{buffered: 1, in_flight: 0, backoff_ms: ms} = Writer.stats(writer)
    assert is_integer(ms)
  end

  # TC-1.5.8
  test "the Cupel supervisor starts the writer under its name" do
    name = unique_name()
    start_supervised!({Cupel, name: name, repo: Cupel.Test.Repo})

    writer = Module.concat(name, "Writer")
    assert is_pid(await_work_tree(name))
    assert is_pid(Process.whereis(Module.concat(name, "TaskSupervisor")))
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}

    # The writer runs in the work tree (US-1.18). which_children lists the last started
    # first; the task supervisor starts before the writer.
    task_sup = Module.concat(name, "TaskSupervisor")

    ids =
      Module.concat(name, "WorkTree")
      |> Supervisor.which_children()
      |> Enum.map(&elem(&1, 0))
      |> Enum.reverse()

    assert [^task_sup, ^writer | _] = ids
  end

  test "the writer's child spec waits for the drain" do
    config = config(writer_insert_timeout_ms: 2_000)
    assert %{shutdown: 3_000} = Writer.child_spec(config: config)
  end

  # Hardening #11 items 9, 11, 5 and 12: the caller redacts, bounds and sizes the span; the
  # overload gate counts the bytes in flight to the writer, off-heap binaries included.
  describe "the caller bounds and the byte gate" do
    defp mailbox_spans(writer) do
      {:messages, messages} = Process.info(Process.whereis(writer), :messages)
      for {:"$gen_cast", {:span, span, _size}} <- messages, do: span
    end

    defp pending_bytes(writer) do
      %Cupel.Config{writer_bytes: counter} = Process.get({:writer_config, writer})
      :counters.get(counter, 1)
    end

    test "a span's fields are bounded before it is sent to the writer" do
      writer = start_writer(insert_fun: reporting_insert(), max_field_bytes: 1_024)
      :sys.suspend(writer)

      big = String.duplicate("x", 200_000)
      enqueue(span(%{output: big, error: big}), server: writer)

      assert [%{output: %{"cupel.truncated" => true, "bytes" => 200_000}, error: error}] =
               mailbox_spans(writer)

      assert byte_size(error) < 1_100
      :sys.resume(writer)
    end

    test "the gate counts the bytes sent and not yet taken, off-heap binaries included" do
      writer =
        start_writer(
          insert_fun: reporting_insert(),
          max_writer_bytes: 1_000_000,
          max_field_bytes: 1_000_000,
          writer_batch_size: 100
        )

      :sys.suspend(writer)
      blob = :crypto.strong_rand_bytes(300_000)

      for _ <- 1..3, do: enqueue(span(%{output: blob}), server: writer)
      refute_received {:event, _, _, %{reason: :overloaded}}

      enqueue(span(%{output: blob}), server: writer)

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :overloaded, writer: ^writer}},
                     1_000

      assert pending_bytes(writer) > 900_000
      :sys.resume(writer)
      assert %{buffered: 3} = Writer.stats(writer)
      assert pending_bytes(writer) == 0

      # Taken in, the bytes no longer count against the gate (the buffer bounds them).
      enqueue(span(%{output: "small"}), server: writer)
      assert %{buffered: 4} = Writer.stats(writer)
      refute_received {:event, _, _, %{reason: :overloaded}}
    end

    # Hardening #12 review 4: the gate adds first and checks the sum, so callers running at
    # once cannot all pass on one reading.
    test "concurrent callers never send more than max_writer_bytes" do
      writer =
        start_writer(
          insert_fun: reporting_insert(),
          max_writer_bytes: 1_000_000,
          max_field_bytes: 1_000_000,
          writer_batch_size: 100
        )

      config = Process.get({:writer_config, writer})
      :sys.suspend(writer)
      blob = :crypto.strong_rand_bytes(300_000)

      tasks =
        for _ <- 1..64 do
          Task.async(fn ->
            receive do
              :go -> Writer.enqueue(span(%{output: blob}), server: writer, config: config)
            end
          end)
        end

      Enum.each(tasks, &send(&1.pid, :go))
      Task.await_many(tasks, 5_000)

      assert pending_bytes(writer) <= 1_000_000
      assert length(mailbox_spans(writer)) <= 3
      :sys.resume(writer)
    end

    # Hardening #12 review 13: the batch in flight counts against max_writer_bytes, so the
    # buffer and that batch together stay inside it.
    test "the buffer and the batch in flight together stay inside max_writer_bytes" do
      hanging = fn _, _ -> Process.sleep(:infinity) end

      writer =
        start_writer(
          insert_fun: hanging,
          max_writer_bytes: 1_000_000,
          max_field_bytes: 1_000_000,
          writer_batch_size: 2
        )

      blob = :crypto.strong_rand_bytes(300_000)
      for _ <- 1..2, do: enqueue(span(%{output: blob}), server: writer)
      assert %{in_flight: 2, buffered: 0} = Writer.stats(writer)

      :sys.suspend(writer)
      for _ <- 1..3, do: enqueue(span(%{output: blob}), server: writer)
      :sys.resume(writer)

      assert %{in_flight: 2, buffered: 1} = Writer.stats(writer)
    end

    test "a restarted writer starts its byte count at zero" do
      writer = start_writer(insert_fun: reporting_insert())
      %Cupel.Config{writer_bytes: counter} = Process.get({:writer_config, writer})
      :counters.add(counter, 1, 5_000)

      pid = Process.whereis(writer)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

      assert wait_restarted(writer, pid) != pid
      assert pending_bytes(writer) == 0
    end

    test "a span larger than max_span_bytes before bounding is stored truncated (item 11)" do
      writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 1)
      image = Base.encode64(:crypto.strong_rand_bytes(900_000))

      enqueue(span(%{input: image}), server: writer)

      assert_receive {:inserted, [%{input: %{"cupel.truncated" => true, "head" => head}}]},
                     1_000

      assert byte_size(head) == 65_536
      refute_received {:event, _, _, %{reason: :too_large}}
    end

    test "a span still over max_span_bytes after bounding is dropped as too large" do
      writer =
        start_writer(
          insert_fun: reporting_insert(),
          max_field_bytes: 1_000_000,
          max_span_bytes: 100_000
        )

      enqueue(span(%{input: String.duplicate("x", 200_000)}), server: writer)

      assert_receive {:event, [:cupel, :writer, :dropped], %{count: 1},
                      %{reason: :too_large, writer: ^writer}},
                     1_000

      assert pending_bytes(writer) == 0
    end

    test "name, model and provider are cut to 1 KB; scope is not cut (item 5)" do
      writer = start_writer(insert_fun: reporting_insert(), writer_batch_size: 1)
      long = String.duplicate("é", 3_000)

      enqueue(span(%{name: long, model: long, provider: long}), server: writer)
      assert_receive {:inserted, [stored]}, 1_000

      for field <- [:name, :model, :provider] do
        value = Map.fetch!(stored, field)
        assert String.valid?(value)
        assert byte_size(value) < 1_100
        assert value =~ "(truncated, 6000 bytes)"
      end

      scope = String.duplicate("s", 2_000)
      enqueue(span(%{scope: scope}), server: writer)
      assert_receive {:inserted, [%{scope: ^scope}]}, 1_000
    end
  end

  # Hardening #11 item 8: a span Postgres refuses is counted invalid; the batch is not
  # retried and nothing else waits behind it.
  test "a span the database refuses does not hold the buffer" do
    writer = start_writer(insert_fun: &Cupel.Store.insert_all/2)
    Sandbox.allow(Repo, self(), Process.whereis(writer))

    enqueue(span(%{scope: Base.encode16(:crypto.strong_rand_bytes(1_500))}), server: writer)
    enqueue(span(%{input: ["a" | "b"]}), server: writer)
    enqueue(span(%{}), server: writer)
    assert Writer.flush(writer) == :ok

    assert_receive {:event, [:cupel, :writer, :flush], %{count: 1, invalid: 2}, _}, 1_000
    assert Writer.stats(writer) == %{buffered: 0, in_flight: 0, backoff_ms: nil}
    refute_received {:event, [:cupel, :writer, :insert_error], _, _}
  end

  # Waits, without sleeping, until the supervisor has restarted the writer under its name.
  defp wait_restarted(writer, old) do
    case Process.whereis(writer) do
      pid when is_pid(pid) and pid != old ->
        _ = Writer.stats(writer)
        pid

      _ ->
        wait_restarted(writer, old)
    end
  end

  # Waits until the attempt in flight has settled, without sleeping: a stats call is
  # handled after every message already in the writer's mailbox.
  defp wait_settled(writer) do
    case Writer.stats(writer) do
      %{in_flight: 0} = stats -> stats
      _ -> wait_settled(writer)
    end
  end
end
