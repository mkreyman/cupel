defmodule Cupel.InternalError do
  @moduledoc false

  # The rescue boundary every Cupel entry point and the Guardian share (US-1.18 AC-1.18.3):
  # a fault in Cupel's own bookkeeping is reported as [:cupel, :internal_error] and never
  # reaches the caller. Logs nothing; a host watches the event. The event's reason is the
  # shape of what failed (describe/1), never an inspected host value (gap analysis G2).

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
  `%{name: instance, function: function, kind: kind, reason: describe(reason)}`: the shape
  of the reason, never a host value. Never raises.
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

  @doc """
  The shape of `term` as text, for telemetry metadata, which a host may log or ship: atoms
  and `nil` as `inspect/1` prints them, an exception as its module name, any other struct
  as `%Module{}`, a tuple element by element (three levels deep, then `tuple`), and every
  other value as its type name (`string`, `integer`, `map`, `list`, ...). It never prints a
  string, number, map or list the term holds, because those can be host data (a prompt, a
  patient's details, an exception message quoting them). Never raises.
  """
  @spec describe(term()) :: String.t()
  def describe(term) do
    shape(term, 3)
  rescue
    _ -> "term"
  end

  defp shape(%module{__exception__: true}, _depth), do: inspect(module)
  defp shape(%module{}, _depth), do: "%" <> inspect(module) <> "{}"
  defp shape(atom, _depth) when is_atom(atom), do: inspect(atom)
  defp shape(tuple, 0) when is_tuple(tuple), do: "tuple"

  defp shape(tuple, depth) when is_tuple(tuple) do
    inner = tuple |> Tuple.to_list() |> Enum.map_join(", ", &shape(&1, depth - 1))
    "{" <> inner <> "}"
  end

  defp shape(value, _depth) when is_binary(value), do: "string"
  defp shape(value, _depth) when is_bitstring(value), do: "bitstring"
  defp shape(value, _depth) when is_integer(value), do: "integer"
  defp shape(value, _depth) when is_float(value), do: "float"
  defp shape(value, _depth) when is_map(value), do: "map"
  defp shape(value, _depth) when is_list(value), do: "list"
  defp shape(value, _depth) when is_pid(value), do: "pid"
  defp shape(value, _depth) when is_reference(value), do: "reference"
  defp shape(value, _depth) when is_function(value), do: "function"
  defp shape(value, _depth) when is_port(value), do: "port"
end
