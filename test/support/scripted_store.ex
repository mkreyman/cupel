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
    if opts[:limit] == 1 and is_nil(opts[:model]) do
      {:error, :timeout}
    else
      opts = record(:list_traces, opts)
      script(opts, {:ok, []}, fn -> Store.list_traces(opts) end)
    end
  end

  @spec count_traces(keyword()) :: term()
  def count_traces(opts) do
    opts = record(:count_traces, opts)
    script(opts, {:ok, 0}, fn -> Store.count_traces(opts) end)
  end

  # "__many__" answers the cap: more than 10,000 matching traces.
  @spec count_traces_capped(keyword()) :: term()
  # "__count_down__" fails only the count.
  def count_traces_capped(opts) do
    model = opts[:model]
    opts = record(:count_traces_capped, opts)

    case model do
      "__many__" -> {:ok, 10_001}
      "__count_down__" -> {:error, :unavailable}
      _ -> script(opts, {:ok, 0}, fn -> Store.count_traces_capped(opts) end)
    end
  end

  @spec trace_totals([String.t()], keyword()) :: term()
  def trace_totals(ids, opts),
    do: script(opts, {:ok, %{}}, fn -> Store.trace_totals(ids, opts) end)

  @spec get_trace(String.t(), keyword()) :: term()
  def get_trace("__timeout__", _opts), do: {:error, :timeout}
  def get_trace("__down__", _opts), do: {:error, :unavailable}

  # Reports the options to the test process (the LiveView's $callers) and finds nothing.
  def get_trace("__record__", opts) do
    for pid <- test_pids(), do: send(pid, {:get_trace_opts, opts})
    {:error, :not_found}
  end

  # One stored-looking span whose own read (get_span/3) is scripted by the trace id.
  def get_trace("__span_" <> _ = trace_id, _opts) do
    span = %Cupel.Span{
      trace_id: trace_id,
      span_id: "s1",
      kind: :llm,
      name: "scripted",
      status: :ok,
      started_at: DateTime.utc_now()
    }

    {:ok, %{spans: [span], truncated: false}}
  end

  def get_trace(trace_id, opts),
    do: script(opts, {:error, :not_found}, fn -> Store.get_trace(trace_id, opts) end)

  # "__span_timeout__" / "__span_down__" fail; "__span_record__" sends its options to the
  # test process and finds nothing.
  @spec get_span(String.t(), String.t(), keyword()) :: term()
  def get_span("__span_timeout__", _span_id, _opts), do: {:error, :timeout}
  def get_span("__span_down__", _span_id, _opts), do: {:error, :unavailable}

  def get_span("__span_record__", _span_id, opts) do
    for pid <- test_pids(), do: send(pid, {:get_span_opts, opts})
    {:error, :not_found}
  end

  def get_span(trace_id, span_id, opts), do: Store.get_span(trace_id, span_id, opts)

  # The MCP usage_summary tool reads usage/1 through the dashboard store too.
  @spec usage(keyword()) :: term()
  def usage(opts), do: Store.usage(opts)

  # "__order__", "__many__" and "__count_down__" report each call to the test process
  # ({:store_call, name}) and read as if no :model filter were set.
  defp script(opts, empty, delegate) do
    case opts[:model] do
      "__timeout__" -> {:error, :timeout}
      "__down__" -> {:error, :unavailable}
      "__empty__" -> empty
      _ -> delegate.()
    end
  end

  @spec record(atom(), keyword()) :: keyword()
  def record(name, opts) do
    if opts[:model] in ["__order__", "__many__", "__count_down__"] do
      for pid <- test_pids(), do: send(pid, {:store_call, name})
      Keyword.delete(opts, :model)
    else
      opts
    end
  end

  # The test process: a LiveView's $callers, or the caller itself when the store runs in the
  # test process (the MCP plug in a ConnCase test).
  defp test_pids do
    case Process.get(:"$callers") do
      [_ | _] = callers -> callers
      _ -> [self()]
    end
  end
end
