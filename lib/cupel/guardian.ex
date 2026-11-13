defmodule Cupel.Guardian do
  @moduledoc false

  # Restarts an instance's work tree (Cupel.WorkTree) with backoff after it gives up
  # (US-1.18). OTP supervisors restart at once and a supervisor past its intensity exits
  # for good; the Guardian monitors the :temporary work tree, counts each give-up, and
  # starts it again after Cupel.Backoff.delay(attempt, restart_backoff_min_ms..max_ms), so
  # a persistent bug is retried ever more slowly while the host keeps running. A tree that
  # stays up for restart_stable_ms resets the count.
  #
  # Timers carry a ref ({:restart, ref}, {:stable, ref}); a stale one is ignored. Every
  # callback runs Cupel's own bookkeeping (telemetry, the :send_after and :rand seams,
  # Backoff.delay/2) inside the rescue boundary: a fault there emits
  # [:cupel, :internal_error], keeps the state, and while the tree is down still schedules a
  # restart (after restart_backoff_max_ms when the delay could not be computed). The
  # Guardian starts after the work supervisor under a one_for_all supervisor, so it never
  # outlives a tree it did not start and never sees an orderly stop.
  #
  # Test seams (options): :work_tree_spec, :work_supervisor, :send_after (default
  # config.restart_send_after) and :rand (default config.restart_rand).

  use GenServer

  alias Cupel.Backoff
  alias Cupel.Config
  alias Cupel.InternalError

  @doc "Starts the Guardian of `opts[:config]`, registered as `Module.concat(name, Guardian)`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    %Config{name: name} = Keyword.fetch!(opts, :config)
    GenServer.start_link(__MODULE__, opts, name: Module.concat(name, Guardian))
  end

  @impl GenServer
  def init(opts) do
    %Config{name: name} = config = Keyword.fetch!(opts, :config)

    state = %{
      config: config,
      name: name,
      work_supervisor: Keyword.get(opts, :work_supervisor, Module.concat(name, WorkSupervisor)),
      spec:
        Keyword.get_lazy(opts, :work_tree_spec, fn ->
          Cupel.WorkTree.child_spec(config: config)
        end),
      send_after: Keyword.get(opts, :send_after, config.restart_send_after),
      rand: Keyword.get(opts, :rand, config.restart_rand),
      attempt: 0,
      ref: nil,
      stable_ref: nil,
      tree: nil,
      monitor: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state), do: {:noreply, guard(state, :start, &start_tree/1)}

  @impl GenServer
  def handle_info({:restart, ref}, %{ref: ref, tree: nil} = state) when is_reference(ref),
    do: {:noreply, guard(%{state | ref: nil}, :restart, &start_tree/1)}

  def handle_info({:stable, ref}, %{stable_ref: ref, tree: tree} = state)
      when is_reference(ref) and is_pid(tree),
      do: {:noreply, guard(state, :stable, &stable/1)}

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state)
      when is_reference(monitor) do
    state = %{state | tree: nil, monitor: nil, stable_ref: nil}
    {:noreply, guard(state, :down, &give_up(&1, reason))}
  end

  def handle_info(_stale, state), do: {:noreply, state}

  ## Work tree

  defp start_tree(state) do
    result =
      try do
        DynamicSupervisor.start_child(state.work_supervisor, state.spec)
      catch
        :exit, reason -> {:error, {:exit, reason}}
      end

    case result do
      {:ok, pid} -> started(state, pid)
      {:ok, pid, _info} -> started(state, pid)
      {:error, {:already_started, pid}} when is_pid(pid) -> started(state, pid)
      {:error, reason} -> give_up(state, reason)
      :ignore -> give_up(state, :ignore)
    end
  end

  defp started(state, pid) do
    monitor = Process.monitor(pid)
    stable_ref = make_ref()
    schedule(state, {:stable, stable_ref}, state.config.restart_stable_ms)
    %{state | tree: pid, monitor: monitor, stable_ref: stable_ref}
  end

  defp stable(state) do
    attempts = state.attempt

    InternalError.safely(state.name, :tree_up, :ok, fn ->
      :telemetry.execute([:cupel, :tree, :up], %{after_attempts: attempts}, %{name: state.name})
    end)

    %{state | attempt: 0, stable_ref: nil}
  end

  # A work tree that exited or failed to start: count it, report it, schedule its restart.
  defp give_up(state, reason) do
    attempt = state.attempt + 1
    %{restart_backoff_min_ms: min, restart_backoff_max_ms: max} = state.config

    delay =
      InternalError.safely(state.name, :restart_delay, max, fn ->
        Backoff.delay(attempt, min: min, max: max, rand: state.rand)
      end)

    InternalError.safely(state.name, :tree_down, :ok, fn ->
      :telemetry.execute(
        [:cupel, :tree, :down],
        %{attempt: attempt, delay_ms: delay},
        %{name: state.name, reason: reason}
      )
    end)

    ref = make_ref()
    schedule(state, {:restart, ref}, delay)
    %{state | attempt: attempt, ref: ref}
  end

  ## Rescue boundary

  # Runs a callback's work; on a fault keeps the state as it was and, while no work tree
  # runs, makes sure a restart is pending.
  defp guard(state, function, fun) do
    fun.(state)
  rescue
    exception -> recover(state, function, :error, exception)
  catch
    kind, reason -> recover(state, function, kind, reason)
  end

  defp recover(state, function, kind, reason) do
    InternalError.emit(state.name, function, kind, reason)

    case state do
      %{tree: nil} ->
        ref = make_ref()
        schedule(state, {:restart, ref}, state.config.restart_backoff_max_ms)
        %{state | ref: ref}

      _ ->
        state
    end
  end

  # Schedules through the :send_after seam; if the seam fails, through Process.send_after/3,
  # so a broken seam never leaves a restart unscheduled.
  defp schedule(state, message, delay) do
    state.send_after.(self(), message, delay)
    :ok
  rescue
    exception -> fallback_schedule(state, message, delay, :error, exception)
  catch
    kind, reason -> fallback_schedule(state, message, delay, kind, reason)
  end

  defp fallback_schedule(state, message, delay, kind, reason) do
    InternalError.emit(state.name, :send_after, kind, reason)
    Process.send_after(self(), message, delay)
    :ok
  end
end
