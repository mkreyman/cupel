defmodule Cupel.Writer do
  @moduledoc false

  # One buffered writer per instance and node. The host's process redacts a span, bounds its
  # fields (Cupel.Redactor.Pipeline.prepare/2) and casts it here with its size (enqueue/2
  # never waits and never raises), so the writer never holds unredacted or unbounded
  # content, not in its mailbox, its state or a crash report (format_status/1 shows counts
  # only), and the one writer never spends CPU on a field bound (hardening #11 item 9). The
  # writer prices each span, buffers it, and sends batches to the insert function
  # (Cupel.Store.insert_all/2) in a task, so it keeps receiving and enforcing its bound
  # while the database is slow.
  #
  # Bounded in four places, all by counts and by :erlang.external_size/1 bytes, never by
  # Process.info(:memory), which does not count off-heap binaries, where large prompts live:
  # the caller drops a span when the writer's mailbox is past max_queue messages, or when
  # the bytes sent and not yet taken in (config.writer_bytes, a :counters ref the caller
  # adds to and the writer subtracts from on receipt) would pass max_writer_bytes; the
  # buffer drops its oldest spans past writer_buffer_size spans, or when it and the batch in
  # flight together pass max_writer_bytes bytes; and an insert that does not answer within
  # writer_insert_timeout_ms is killed and counted as a failure, its batch retried with half
  # as many spans (the size doubles back after each success). A writer that starts sets the
  # counter to zero: what a dead writer's mailbox held is gone. A span sent while the old
  # writer died and counted after the reset is subtracted once too often, so the count can
  # sit below the truth by such spans until the next restart; it never sits above it for
  # longer than a restart. Failures
  # back off through Cupel.Backoff with jitter, each one emitting [:cupel, :writer,
  # :insert_error]; a retried batch is the same, already redacted spans, and
  # Store.insert_all/2 is ON CONFLICT DO NOTHING, so a batch whose first attempt did commit
  # is stored once.
  #
  # Timers carry a ref of their own ({:flush, ref}, {:retry, ref}, {:insert_deadline, ref}),
  # so a stale one is ignored. The bare :flush and :retry messages start an attempt at once
  # (tests and an operator use them); neither jumps a backoff that is running.

  use GenServer

  alias Cupel.Backoff
  alias Cupel.Config
  alias Cupel.Cost
  alias Cupel.InternalError
  alias Cupel.Redactor.Pipeline

  @type stats :: %{
          buffered: non_neg_integer(),
          in_flight: non_neg_integer(),
          backoff_ms: pos_integer() | nil
        }

  @doc """
  The child spec. Its shutdown leaves the drain on stop `writer_insert_timeout_ms` plus a
  second, so the supervisor does not kill it.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %Config{} = config = Keyword.fetch!(opts, :config)

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: config.writer_insert_timeout_ms + 1_000
    }
  end

  @doc """
  Starts a writer. Options: `:config` (required `%Cupel.Config{}`), `:name` (default
  `Cupel.Writer`), `:task_supervisor` (default `Module.concat(config.name, TaskSupervisor)`),
  `:insert_fun` (default `&Cupel.Store.insert_all/2`), `:rand` (default `&:rand.uniform/1`,
  for the backoff jitter) and `:send_after` (default `&Process.send_after/3`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Redacts `span_map` and bounds its fields in the calling process, hands it to the writer
  and returns `:ok` without waiting on the writer. Options: `:server` (default
  `Cupel.Writer`), `:instance` (default `Cupel`, for the telemetry metadata and to find the
  configuration), `:config` (the `%Cupel.Config{}` whose `:redactors`, `:max_field_bytes`
  and bounds apply; default the configuration of `:instance`), and, each defaulting to the
  configuration's, `:max_queue` (`writer_buffer_size` messages in the writer's mailbox),
  `:max_span_bytes` and `:max_writer_bytes` (the bytes sent to the writer and not yet taken
  in, by `:erlang.external_size/1`).

  The span is dropped before it is sent, emitting `[:cupel, :writer, :dropped]` with
  `%{count: 1}`, with reason `:not_running` when no writer runs or no configuration is
  found (so the redactors are unknown), `:overloaded` when the writer's mailbox is over
  `:max_queue` or the bytes on their way to it would pass `:max_writer_bytes`,
  `:redactor_error` when a redactor fails, and `:too_large` when the span is still over
  `:max_span_bytes` or `:max_writer_bytes` after redaction and the `max_field_bytes`
  bound. A fault inside
  enqueue emits `[:cupel, :internal_error]`. Never raises.
  """
  @spec enqueue(term(), keyword()) :: :ok
  def enqueue(span_map, opts \\ []) do
    instance =
      case opts do
        [_ | _] -> Keyword.get(opts, :instance, Cupel)
        _ -> Cupel
      end

    InternalError.safely(instance, :enqueue, :ok, fn -> do_enqueue(span_map, instance, opts) end)
  end

  # Without a configuration the redactors are unknown, and an unredacted span is never
  # sent: Cupel.init/1 stores the configuration before it starts the writer, so this happens
  # only for a writer no instance started.
  defp do_enqueue(span_map, instance, opts) do
    server = Keyword.get(opts, :server, __MODULE__)

    with {:ok, pid} <- writer_pid(server),
         {:ok, config} <- config(instance, opts) do
      send_span(span_map, pid, server, instance, config, opts)
    else
      :error -> dropped(server, instance, 1, :not_running)
    end

    :ok
  end

  # Redaction and the field bound run here, in the caller's process, so the writer only
  # ever receives a redacted, bounded span (gap analysis G2, hardening #11 item 9). The
  # mailbox length is checked first, so an overloaded writer costs its callers no redaction.
  defp send_span(span_map, pid, server, instance, config, opts) do
    max_queue = Keyword.get(opts, :max_queue, config.writer_buffer_size)

    if queue_len(pid) > max_queue do
      dropped(server, instance, 1, :overloaded)
    else
      case Pipeline.prepare(span_map, config) do
        {:ok, bounded} -> send_bounded(bounded, server, instance, config, opts)
        {:error, _} -> dropped(server, instance, 1, :redactor_error)
      end
    end
  end

  defp send_bounded(span, server, instance, config, opts) do
    max_span_bytes = Keyword.get(opts, :max_span_bytes, config.max_span_bytes)
    max_writer_bytes = Keyword.get(opts, :max_writer_bytes, config.max_writer_bytes)
    size = :erlang.external_size(span)

    cond do
      # A span past the whole byte bound would never fit, however idle the writer.
      size > max_span_bytes or size > max_writer_bytes ->
        dropped(server, instance, 1, :too_large)

      reserve(config, size, max_writer_bytes) ->
        GenServer.cast(server, {:span, span, size})

      true ->
        dropped(server, instance, 1, :overloaded)
    end
  end

  # Adds the span's bytes first and checks the sum after, giving them back on overflow, so
  # callers running at once cannot all pass on one reading (hardening #12 review 4). The
  # counter is sequentially consistent (no :write_concurrency, Cupel.Config), so the last
  # caller to keep its bytes saw every earlier keeper's: what is sent and not yet taken in
  # never passes max_writer_bytes. Two callers can both give back when only one had to.
  defp reserve(%Config{writer_bytes: nil}, _size, _max), do: true

  defp reserve(%Config{writer_bytes: counter}, size, max) do
    :counters.add(counter, 1, size)

    if :counters.get(counter, 1) > max do
      :counters.sub(counter, 1, size)
      false
    else
      true
    end
  end

  defp config(instance, opts) do
    case Keyword.get(opts, :config) do
      %Config{} = config -> {:ok, config}
      _ -> Config.fetch(instance)
    end
  end

  @doc """
  Sends every buffered span now, after the insert in flight, and returns `:ok` when the
  buffer is empty or an insert failed (the failed batch stays buffered, with a new
  backoff). A backoff already running is cancelled: the buffer is sent at once. Each insert
  is still bounded by `writer_insert_timeout_ms`, also when `timeout` is `:infinity`.

  Returns `{:error, :not_running}` when no writer runs under `server`, and
  `{:error, :timeout}` when `timeout` passes before the buffer is empty. An insert still in
  flight at that moment is not stopped: it completes (or times out) as it would have without
  the call, and what is still buffered is sent by the writer's own schedule.
  """
  @spec flush(GenServer.server(), timeout()) :: :ok | {:error, :not_running | :timeout}
  def flush(server, timeout \\ 5_000)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
    GenServer.call(server, {:flush, timeout}, call_timeout(timeout))
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_running}
  end

  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(timeout), do: timeout + 1_000

  @doc "The writer's buffer, the spans in flight and the current backoff (nil when none)."
  @spec stats(GenServer.server()) :: stats()
  def stats(server), do: GenServer.call(server, :stats)

  ## Server

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    %Config{} = config = Keyword.fetch!(opts, :config)
    # What a previous writer's mailbox held died with it.
    if config.writer_bytes, do: :counters.put(config.writer_bytes, 1, 0)

    {:ok,
     %{
       config: config,
       name: Keyword.get(opts, :name, __MODULE__),
       task_supervisor:
         Keyword.get(opts, :task_supervisor, Module.concat(config.name, TaskSupervisor)),
       insert_fun: Keyword.get(opts, :insert_fun, &Cupel.Store.insert_all/2),
       rand: Keyword.get(opts, :rand, &:rand.uniform/1),
       send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
       # Buffered spans as {span, bytes}, oldest first; bytes is their sum.
       queue: :queue.new(),
       len: 0,
       bytes: 0,
       in_flight: nil,
       # The bytes of the batch in flight, counted against max_writer_bytes with the buffer's
       # (hardening #12 review 13).
       in_flight_bytes: 0,
       # The most spans the next insert sends: halved by an insert that timed out, doubled
       # by one that succeeded, between 1 and writer_batch_size (hardening #12 review 3).
       batch_limit: config.writer_batch_size,
       failures: 0,
       backoff_ms: nil,
       retry_ref: nil,
       flush_ref: nil,
       # Models already warned about as unpriced (Cupel.Cost), once per writer.
       warned: MapSet.new()
     }}
  end

  @impl GenServer
  # The span arrives redacted and bounded, with its size (enqueue/2); taking it in moves its
  # bytes from the caller's count to the buffer's. Priced once, before buffering, so a retry
  # never reprices; the price's few bytes are not counted.
  def handle_cast({:span, span, size}, state) do
    if state.config.writer_bytes, do: :counters.sub(state.config.writer_bytes, 1, size)
    {priced, warned} = Cost.apply(span, state.config.prices, state.warned)
    was_empty = state.len == 0

    state =
      %{
        state
        | queue: :queue.in({priced, size}, state.queue),
          len: state.len + 1,
          bytes: state.bytes + size,
          warned: warned
      }
      |> trim()
      |> schedule_tick_if(was_empty)

    {:noreply, maybe_send_full(state)}
  end

  def handle_cast(_other, state), do: {:noreply, state}

  # What :sys.get_status/1 and a crash report show: counts, never a span (defence in depth
  # for a span a redactor passed through, or a deployment with no redactor).
  @impl GenServer
  def format_status(status) do
    status
    |> update_present(:state, &status_state/1)
    |> update_present(:message, &status_message/1)
  end

  defp update_present(map, key, fun) do
    case map do
      %{^key => value} -> %{map | key => fun.(value)}
      _ -> map
    end
  end

  defp status_state(%{queue: _} = state) do
    %{
      name: state.name,
      instance: state.config.name,
      buffered: state.len,
      buffered_bytes: state.bytes,
      in_flight: if(state.in_flight, do: state.in_flight.count, else: 0),
      failures: state.failures,
      backoff_ms: state.backoff_ms
    }
  end

  defp status_state(_other), do: :hidden

  # Any {:span, ...} message is hidden, whatever its arity.
  defp status_message({:"$gen_cast", span}) when is_tuple(span) and elem(span, 0) == :span,
    do: {:"$gen_cast", {:span, :hidden}}

  defp status_message(span) when is_tuple(span) and elem(span, 0) == :span, do: {:span, :hidden}
  defp status_message(message), do: message

  @impl GenServer
  def handle_call(:stats, _from, state) do
    in_flight = if state.in_flight, do: state.in_flight.count, else: 0
    {:reply, %{buffered: state.len, in_flight: in_flight, backoff_ms: state.backoff_ms}, state}
  end

  def handle_call({:flush, timeout}, _from, state) do
    {reply, state} = drain(state, deadline(timeout), :flush)
    # A drain cut short by the deadline leaves spans buffered: the async path takes over.
    {:reply, reply, next(state)}
  end

  @impl GenServer
  def handle_info({:flush, ref}, %{flush_ref: ref} = state) when is_reference(ref),
    do: {:noreply, attempt(%{state | flush_ref: nil})}

  def handle_info(:flush, state), do: {:noreply, attempt(state)}

  def handle_info({:retry, ref}, %{retry_ref: ref} = state) when is_reference(ref),
    do: {:noreply, attempt(%{state | retry_ref: nil})}

  def handle_info(:retry, state), do: {:noreply, attempt(%{state | retry_ref: nil})}

  def handle_info({ref, result}, %{in_flight: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> settle(result) |> next()}
  end

  def handle_info(
        {:DOWN, ref, :process, _, reason},
        %{in_flight: %{task: %Task{ref: ref}}} = state
      ),
      do: {:noreply, state |> settle({:error, {:exit, reason}}) |> next()}

  def handle_info({:insert_deadline, ref}, %{in_flight: %{deadline: ref} = in_flight} = state) do
    kill(state, in_flight.task)
    {:noreply, state |> settle({:error, :timeout}) |> next()}
  end

  def handle_info(_stale, state), do: {:noreply, state}

  @impl GenServer
  def terminate(reason, state) when reason in [:normal, :shutdown] do
    drain(state, deadline(state.config.writer_insert_timeout_ms), :terminate)
    :ok
  end

  def terminate({:shutdown, _}, state), do: terminate(:shutdown, state)
  def terminate(_reason, _state), do: :ok

  ## Buffer

  # Drops the oldest spans while the buffer is past writer_buffer_size spans, or the buffer
  # and the batch in flight together are past max_writer_bytes bytes, and reports them as
  # one :buffer_full event. The batch in flight is never dropped.
  defp trim(state) do
    case drop_oldest(state, 0) do
      {state, 0} ->
        state

      {state, dropped} ->
        emit_dropped(state, dropped, :buffer_full)
        state
    end
  end

  defp drop_oldest(%{config: config} = state, dropped)
       when state.len > 0 and
              (state.len > config.writer_buffer_size or
                 state.bytes + state.in_flight_bytes > config.max_writer_bytes) do
    {{:value, {_span, size}}, queue} = :queue.out(state.queue)

    drop_oldest(
      %{state | queue: queue, len: state.len - 1, bytes: state.bytes - size},
      dropped + 1
    )
  end

  defp drop_oldest(state, dropped), do: {state, dropped}

  defp schedule_tick_if(%{flush_ref: nil} = state, true) do
    ref = make_ref()
    state.send_after.(self(), {:flush, ref}, state.config.writer_flush_interval_ms)
    %{state | flush_ref: ref}
  end

  defp schedule_tick_if(state, _), do: state

  defp maybe_send_full(state) do
    if state.len >= state.batch_limit, do: attempt(state), else: state
  end

  # Starts an insert unless one is in flight, a backoff is running or nothing is buffered.
  defp attempt(%{in_flight: nil, retry_ref: nil, len: len} = state) when len > 0,
    do: start_insert(state)

  defp attempt(state), do: state

  # After an attempt settles: the next full batch at once, else a tick for what is left.
  defp next(%{in_flight: nil, retry_ref: nil} = state) do
    cond do
      state.len >= state.batch_limit -> start_insert(state)
      state.len > 0 -> schedule_tick_if(state, true)
      true -> state
    end
  end

  defp next(state), do: state

  ## Inserts

  defp start_insert(state) do
    count = min(state.len, state.batch_limit)
    {batch, rest} = :queue.split(count, state.queue)
    batch = :queue.to_list(batch)
    sent = batch |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    state = %{
      state
      | queue: rest,
        len: state.len - count,
        bytes: state.bytes - sent,
        in_flight_bytes: sent
    }

    case spawn_insert(state, batch) do
      {:ok, task} ->
        deadline = make_ref()

        state.send_after.(
          self(),
          {:insert_deadline, deadline},
          state.config.writer_insert_timeout_ms
        )

        in_flight = %{
          task: task,
          batch: batch,
          count: count,
          deadline: deadline,
          # The same bound in ms, for a synchronous drain, which cannot see the timer.
          expires: deadline(state.config.writer_insert_timeout_ms),
          started: System.monotonic_time()
        }

        %{state | in_flight: in_flight}

      :error ->
        in_flight = %{batch: batch, count: count, started: System.monotonic_time()}
        settle(%{state | in_flight: in_flight}, {:error, :no_task_supervisor})
    end
  end

  defp spawn_insert(state, batch) do
    %{insert_fun: fun, config: config} = state
    opts = [config: config, timeout: config.writer_insert_timeout_ms]
    spans = Enum.map(batch, &elem(&1, 0))
    {:ok, Task.Supervisor.async_nolink(state.task_supervisor, fn -> fun.(spans, opts) end)}
  catch
    :exit, _ -> :error
  end

  defp settle(%{in_flight: in_flight} = state, result) do
    case result do
      {:ok, %{inserted: inserted, invalid: invalid}}
      when is_integer(inserted) and is_integer(invalid) ->
        :telemetry.execute(
          [:cupel, :writer, :flush],
          %{
            count: inserted,
            invalid: invalid,
            duration: System.monotonic_time() - in_flight.started
          },
          metadata(state)
        )

        %{
          state
          | in_flight: nil,
            in_flight_bytes: 0,
            failures: 0,
            backoff_ms: nil,
            batch_limit: min(state.batch_limit * 2, state.config.writer_batch_size)
        }

      failure ->
        failures = state.failures + 1
        %{writer_backoff_min_ms: min, writer_backoff_max_ms: max} = state.config
        backoff = Backoff.delay(failures, min: min, max: max, rand: state.rand)
        retry_ref = make_ref()
        state.send_after.(self(), {:retry, retry_ref}, backoff)
        emit_insert_error(state, in_flight, failure, failures, backoff)

        %{
          state
          | in_flight: nil,
            in_flight_bytes: 0,
            batch_limit: batch_limit_after(failure, in_flight.count, state.batch_limit),
            queue: :queue.join(:queue.from_list(in_flight.batch), state.queue),
            len: state.len + in_flight.count,
            bytes: state.bytes + (in_flight.batch |> Enum.map(&elem(&1, 1)) |> Enum.sum()),
            failures: failures,
            backoff_ms: backoff,
            retry_ref: retry_ref
        }
        |> trim()
    end
  end

  # An insert that outlived writer_insert_timeout_ms is retried with half as many spans, so a
  # batch that one insert cannot finish in time (a slow database, or a refused row's
  # bisection over a slow link, Cupel.Store.insert_all/2) never repeats unchanged: the
  # writer gets through whenever a single-span insert fits the deadline. Other failures
  # (the database down) keep the size.
  defp batch_limit_after({:error, :timeout}, count, _limit), do: max(div(count, 2), 1)
  defp batch_limit_after(_failure, _count, limit), do: limit

  defp kill(state, task) do
    Process.demonitor(task.ref, [:flush])
    Task.Supervisor.terminate_child(state.task_supervisor, task.pid)
  catch
    :exit, _ -> Process.exit(task.pid, :kill)
  end

  ## Synchronous drain (flush/2 and a normal shutdown)

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Waits for the insert in flight, then sends batch after batch until the buffer is empty,
  # an insert fails, or the deadline passes; returns {:ok | {:error, :timeout}, state}.
  # A backoff running when it starts is cancelled (its {:retry, ref} becomes stale): an
  # explicit flush and a normal shutdown send the buffer now. A failure during the drain
  # ends it with the new backoff. At the deadline, :terminate kills the insert in flight
  # (shutdown is bounded) and :flush leaves it running, to settle in handle_info/2.
  defp drain(%{in_flight: %{task: task}} = state, deadline, mode) do
    case await(state, task, deadline, mode) do
      {:settled, %{retry_ref: nil} = state} -> drain(state, deadline, mode)
      {:settled, state} -> {:ok, state}
      {:running, state} -> {{:error, :timeout}, state}
    end
  end

  defp drain(%{len: 0} = state, _deadline, _mode), do: {:ok, state}

  defp drain(state, deadline, mode) do
    if remaining(deadline) == 0 do
      {{:error, :timeout}, state}
    else
      state = start_insert(%{state | retry_ref: nil, backoff_ms: nil})

      case state.in_flight do
        %{task: _} -> drain(state, deadline, mode)
        _ -> {:ok, state}
      end
    end
  end

  # The wait is bounded by the drain's deadline and by the insert's own timeout, whichever
  # comes first; only the insert's timeout makes it a failure outside a shutdown.
  defp await(state, task, deadline, mode) do
    insert_left = remaining(state.in_flight.expires)
    wait = min(remaining(deadline), insert_left)

    case Task.yield(task, wait) do
      {:ok, result} ->
        {:settled, settle(state, result)}

      {:exit, reason} ->
        {:settled, settle(state, {:error, {:exit, reason}})}

      nil when mode == :terminate or insert_left <= wait ->
        kill(state, task)
        {:settled, settle(state, {:error, :timeout})}

      nil ->
        {:running, state}
    end
  end

  ## Telemetry

  defp metadata(state), do: %{writer: state.name, name: state.config.name}

  defp emit_dropped(state, count, reason) do
    :telemetry.execute(
      [:cupel, :writer, :dropped],
      %{count: count},
      Map.put(metadata(state), :reason, reason)
    )
  end

  # One event per failed insert attempt (gap analysis G6): the batch goes back to the buffer
  # and is retried after backoff_ms. The reason is a kind, never the error's text, which
  # can quote a row's values.
  defp emit_insert_error(state, in_flight, failure, attempt, backoff) do
    :telemetry.execute(
      [:cupel, :writer, :insert_error],
      %{count: in_flight.count, duration: System.monotonic_time() - in_flight.started},
      Map.merge(metadata(state), %{
        reason: failure_kind(failure),
        attempt: attempt,
        backoff_ms: backoff
      })
    )
  end

  defp failure_kind({:error, :timeout}), do: :timeout
  defp failure_kind({:error, :no_task_supervisor}), do: :no_task_supervisor
  defp failure_kind({:error, {:exit, _}}), do: :exit
  defp failure_kind({:error, %module{__exception__: true}}), do: module
  defp failure_kind({:error, reason}) when is_atom(reason), do: reason
  defp failure_kind(_other), do: :bad_return

  defp dropped(server, instance, count, reason) do
    :telemetry.execute([:cupel, :writer, :dropped], %{count: count}, %{
      writer: server,
      name: instance,
      reason: reason
    })
  end

  # The writer's pid when one runs under `server` on this node.
  defp writer_pid(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() -> {:ok, pid}
      _ -> :error
    end
  end

  # A writer that died since writer_pid/1 has an empty mailbox; the cast is then lost.
  defp queue_len(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len
      nil -> 0
    end
  end
end
