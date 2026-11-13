defmodule Cupel.Test.ScriptedStore do
  @moduledoc false
  # A dashboard store (config :dashboard_store) whose answer is chosen by the :model filter,
  # so a LiveView test drives failures through the URL or the filter form:
  #
  #   "__timeout__"  every call returns {:error, :timeout}
  #   "__down__"     every call returns {:error, :unavailable}
  #   "__empty__"    list_traces {:ok, []}, count_traces {:ok, 0}, trace_totals {:ok, %{}}
  #
  # A list_traces call with limit: 1 and no :model (the empty-state probe) returns
  # {:error, :timeout}. get_trace/2 answers the same way by trace id ("__timeout__",
  # "__down__"), and "__record__" sends its options to the test process. Everything else
  # delegates to Cupel.Store.

  alias Cupel.Store

  @spec list_traces(keyword()) :: term()
  def list_traces(opts) do
    if opts[:limit] == 1 and is_nil(opts[:model]),
      do: {:error, :timeout},
      else: script(opts, {:ok, []}, fn -> Store.list_traces(opts) end)
  end

  @spec count_traces(keyword()) :: term()
  def count_traces(opts), do: script(opts, {:ok, 0}, fn -> Store.count_traces(opts) end)

  @spec trace_totals([String.t()], keyword()) :: term()
  def trace_totals(ids, opts),
    do: script(opts, {:ok, %{}}, fn -> Store.trace_totals(ids, opts) end)

  @spec get_trace(String.t(), keyword()) :: term()
  def get_trace("__timeout__", _opts), do: {:error, :timeout}
  def get_trace("__down__", _opts), do: {:error, :unavailable}

  # Reports the options to the test process (the LiveView's $callers) and finds nothing.
  def get_trace("__record__", opts) do
    for pid <- Process.get(:"$callers", []), do: send(pid, {:get_trace_opts, opts})
    {:error, :not_found}
  end

  def get_trace(trace_id, opts),
    do: script(opts, {:error, :not_found}, fn -> Store.get_trace(trace_id, opts) end)

  # The MCP usage_summary tool reads usage/1 through the dashboard store too.
  @spec usage(keyword()) :: term()
  def usage(opts), do: Store.usage(opts)

  defp script(opts, empty, delegate) do
    case opts[:model] do
      "__timeout__" -> {:error, :timeout}
      "__down__" -> {:error, :unavailable}
      "__empty__" -> empty
      _ -> delegate.()
    end
  end
end
