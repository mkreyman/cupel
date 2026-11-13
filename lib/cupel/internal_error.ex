defmodule Cupel.InternalError do
  @moduledoc false

  # The rescue boundary every Cupel entry point and the Guardian share (US-1.18 AC-1.18.3):
  # a fault in Cupel's own bookkeeping is reported as [:cupel, :internal_error] and never
  # reaches the caller. Logs nothing; a host watches the event.

  @event [:cupel, :internal_error]

  @doc """
  Runs `work`; on a raise, throw or exit inside it, emits `[:cupel, :internal_error]` for
  `instance` and `function` and returns `fallback`. Never raises.
  """
  @spec safely(atom(), atom(), term(), (-> result)) :: result | term() when result: term()
  def safely(instance, function, fallback, work) do
    work.()
  rescue
    exception ->
      emit(instance, function, :error, exception)
      fallback
  catch
    kind, reason ->
      emit(instance, function, kind, reason)
      fallback
  end

  @doc """
  Emits `[:cupel, :internal_error]` with measurements `%{count: 1}` and metadata
  `%{name: instance, function: function, kind: kind, reason: inspected_reason}`. Never raises.
  """
  @spec emit(atom(), atom(), atom(), term()) :: :ok
  def emit(instance, function, kind, reason) do
    :telemetry.execute(@event, %{count: 1}, %{
      name: instance,
      function: function,
      kind: kind,
      reason: describe(reason)
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp describe(reason) do
    inspect(reason)
  rescue
    _ -> "(uninspectable reason)"
  end
end
