defmodule Cupel.Writer do
  @moduledoc false

  # One buffered writer per instance and node. The host's process only casts a span here
  # (enqueue/2 never waits and never raises); the writer redacts it once, buffers it, and
  # sends batches to the insert function (Cupel.Store.insert_all/2) in a task, so it keeps
  # receiving and enforcing its bound while the database is slow.
  #
  # Bounded in three places: the caller drops when the writer's mailbox is past max_queue,
  # the buffer drops its oldest spans past writer_buffer_size, and an insert that does not
  # answer within writer_insert_timeout_ms is killed and counted as a failure. Failures
  # back off through Cupel.Backoff with jitter; a retried batch is the same, already
  # redacted spans, and Store.insert_all/2 is ON CONFLICT DO NOTHING, so a batch whose
  # first attempt did commit is stored once.
  #
  # Timers carry a ref of their own ({:flush, ref}, {:retry, ref}, {:insert_deadline, ref}),
  # so a stale one is ignored. The bare :flush and :retry messages start an attempt at once
  # (tests and an operator use them); neither jumps a backoff that is running.

  use GenServer

  alias Cupel.Backoff
  alias Cupel.Config
  alias Cupel.Cost
  alias Cupel.Redactor

  @default_max_queue 10_000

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
  Hands `span_map` to the writer and returns `:ok` at once. Options: `:server` (default
  `Cupel.Writer`), `:max_queue` (default 10,000) and `:instance` (default `Cupel`, for the
  telemetry metadata). When the writer is not running or its mailbox holds more than
  `:max_queue` messages the span is dropped and `[:cupel, :writer, :dropped]` is emitted
  with reason `:not_running` or `:overloaded`. Never raises.
  """
  @spec enqueue(term(), keyword()) :: :ok
  def enqueue(span_map, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    instance = Keyword.get(opts, :instance, Cupel)
    max_queue = Keyword.get(opts, :max_queue, @default_max_queue)

    case queue_len(server) do
      nil -> dropped(server, instance, 1, :not_running)
      len when len > max_queue -> dropped(server, instance, 1, :overloaded)
      _ -> GenServer.cast(server, {:span, span_map})
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Sends every buffered span now, after the insert in flight, and returns `:ok` when the
  buffer is empty or an insert failed (the failed batch stays buffered, with its backoff).
  Returns `{:error, :not_running}` when no writer runs under `server` and
  `{:error, :timeout}` when the drain takes longer than `timeout`.
  """
  @spec flush(GenServer.server(), timeout()) :: :ok | {:error, :not_running | :timeout}
  def flush(server, timeout \\ 5_000) do
    GenServer.call(server, {:flush, timeout}, timeout + 1_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_running}
  end

  @doc "The writer's buffer, the spans in flight and the current backoff (nil when none)."
  @spec stats(GenServer.server()) :: stats()
  def stats(server), do: GenServer.call(server, :stats)

  ## Server

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    %Config{} = config = Keyword.fetch!(opts, :config)

    {:ok,
     %{
       config: config,
       name: Keyword.get(opts, :name, __MODULE__),
       task_supervisor:
         Keyword.get(opts, :task_supervisor, Module.concat(config.name, TaskSupervisor)),
       insert_fun: Keyword.get(opts, :insert_fun, &Cupel.Store.insert_all/2),
       rand: Keyword.get(opts, :rand, &:rand.uniform/1),
       send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
       queue: :queue.new(),
       len: 0,
       in_flight: nil,
       failures: 0,
       backoff_ms: nil,
       retry_ref: nil,
       flush_ref: nil,
       # Models already warned about as unpriced (Cupel.Cost), once per writer.
       warned: MapSet.new()
     }}
  end

  @impl GenServer
  def handle_cast({:span, span}, state) do
    case Redactor.run(span, state.config.redactors) do
      {:ok, redacted} ->
        # Priced once, after redaction and before buffering, so a retry never reprices.
        {priced, warned} = Cost.apply(redacted, state.config.prices, state.warned)
        was_empty = state.len == 0

        state =
          %{state | queue: :queue.in(priced, state.queue), len: state.len + 1, warned: warned}
          |> trim()
          |> schedule_tick_if(was_empty)

        {:noreply, maybe_send_full(state)}

      {:error, _} ->
        emit_dropped(state, 1, :redactor_error)
        {:noreply, state}
    end
  end

  def handle_cast(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:stats, _from, state) do
    in_flight = if state.in_flight, do: state.in_flight.count, else: 0
    {:reply, %{buffered: state.len, in_flight: in_flight, backoff_ms: state.backoff_ms}, state}
  end

  def handle_call({:flush, timeout}, _from, state) do
    {:reply, :ok, drain(state, deadline(timeout))}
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
    drain(state, deadline(state.config.writer_insert_timeout_ms))
    :ok
  end

  def terminate({:shutdown, _}, state), do: terminate(:shutdown, state)
  def terminate(_reason, _state), do: :ok

  ## Buffer

  defp trim(%{len: len, config: %{writer_buffer_size: bound}} = state) when len > bound do
    excess = len - bound
    {_dropped, queue} = :queue.split(excess, state.queue)
    emit_dropped(state, excess, :buffer_full)
    %{state | queue: queue, len: bound}
  end

  defp trim(state), do: state

  defp schedule_tick_if(%{flush_ref: nil} = state, true) do
    ref = make_ref()
    state.send_after.(self(), {:flush, ref}, state.config.writer_flush_interval_ms)
    %{state | flush_ref: ref}
  end

  defp schedule_tick_if(state, _), do: state

  defp maybe_send_full(state) do
    if state.len >= state.config.writer_batch_size, do: attempt(state), else: state
  end

  # Starts an insert unless one is in flight, a backoff is running or nothing is buffered.
  defp attempt(%{in_flight: nil, retry_ref: nil, len: len} = state) when len > 0,
    do: start_insert(state)

  defp attempt(state), do: state

  # After an attempt settles: the next full batch at once, else a tick for what is left.
  defp next(%{in_flight: nil, retry_ref: nil} = state) do
    cond do
      state.len >= state.config.writer_batch_size -> start_insert(state)
      state.len > 0 -> schedule_tick_if(state, true)
      true -> state
    end
  end

  defp next(state), do: state

  ## Inserts

  defp start_insert(state) do
    count = min(state.len, state.config.writer_batch_size)
    {batch, rest} = :queue.split(count, state.queue)
    batch = :queue.to_list(batch)
    state = %{state | queue: rest, len: state.len - count}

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
    {:ok, Task.Supervisor.async_nolink(state.task_supervisor, fn -> fun.(batch, opts) end)}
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

        %{state | in_flight: nil, failures: 0, backoff_ms: nil}

      _failure ->
        failures = state.failures + 1
        %{writer_backoff_min_ms: min, writer_backoff_max_ms: max} = state.config
        backoff = Backoff.delay(failures, min: min, max: max, rand: state.rand)
        retry_ref = make_ref()
        state.send_after.(self(), {:retry, retry_ref}, backoff)

        %{
          state
          | in_flight: nil,
            queue: :queue.join(:queue.from_list(in_flight.batch), state.queue),
            len: state.len + in_flight.count,
            failures: failures,
            backoff_ms: backoff,
            retry_ref: retry_ref
        }
        |> trim()
    end
  end

  defp kill(state, task) do
    Process.demonitor(task.ref, [:flush])
    Task.Supervisor.terminate_child(state.task_supervisor, task.pid)
  catch
    :exit, _ -> Process.exit(task.pid, :kill)
  end

  ## Synchronous drain (flush/2 and a normal shutdown)

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Waits for the insert in flight, then sends batch after batch until the buffer is empty,
  # an insert fails, or the deadline passes. Never starts the async path.
  defp drain(%{in_flight: %{task: task}} = state, deadline) do
    state = await(state, task, deadline)
    if state.in_flight == nil and state.retry_ref == nil, do: drain(state, deadline), else: state
  end

  defp drain(%{len: 0} = state, _deadline), do: state

  defp drain(state, deadline) do
    if remaining(deadline) > 0 and state.retry_ref == nil do
      state = start_insert(state)

      case state.in_flight do
        %{task: _} -> drain(state, deadline)
        _ -> state
      end
    else
      state
    end
  end

  defp await(state, task, deadline) do
    case Task.yield(task, remaining(deadline)) do
      {:ok, result} ->
        settle(state, result)

      {:exit, reason} ->
        settle(state, {:error, {:exit, reason}})

      nil ->
        kill(state, task)
        settle(state, {:error, :timeout})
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

  defp dropped(server, instance, count, reason) do
    :telemetry.execute([:cupel, :writer, :dropped], %{count: count}, %{
      writer: server,
      name: instance,
      reason: reason
    })
  end

  defp queue_len(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, len} -> len
          nil -> nil
        end

      _ ->
        nil
    end
  end
end
