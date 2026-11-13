defmodule Cupel.Context do
  @moduledoc """
  The trace context of the calling process: the span currently open, its trace, its scope
  and the Cupel instance it reports to.

  `Cupel.trace/3` and `Cupel.span/3` keep the context in the calling process only, so a
  span opened in another process (a `Task`, a GenServer call, a pooled worker) starts a
  new trace unless that process is given the context. Read it with `current/0` where the
  work is handed off, pass it as a value, and call `attach/1` first thing in the other
  process:

      ctx = Cupel.Context.current()

      Task.async(fn ->
        Cupel.Context.attach(ctx)
        Cupel.span("tool.search", [kind: :tool], fn -> search(query) end)
      end)

  Spans opened after `attach/1` are children of the span that was current when `ctx` was
  read, in the same trace and scope. `attach(nil)` clears the context. Neither function
  raises.
  """

  # Open spans are a stack in the process dictionary under :"$cupel_context", innermost
  # first, so the context is per process and never read from another one.

  @key :"$cupel_context"

  @enforce_keys [:trace_id, :span_id]
  defstruct [:trace_id, :span_id, scope: nil, instance: Cupel, dropped: false]

  @typedoc """
  `dropped` is true inside a span Cupel refused to record (its `:scope` could not be
  stored): every span and LLM call opened under it, in this process or one it is attached
  to, is dropped too, so none of them is stored under another scope.
  """
  @type t :: %__MODULE__{
          trace_id: String.t(),
          span_id: String.t(),
          scope: String.t() | nil,
          instance: atom(),
          dropped: boolean()
        }

  # One stack entry: the context, and for a span this process opened, the fields
  # annotate/1 merged into it. An attached context has no open span (fields nil).
  @typep entry :: %{ctx: t(), fields: map() | nil}

  @doc """
  The context of the innermost open span in this process, or of the context attached with
  `attach/1`; nil outside any span.
  """
  @spec current() :: t() | nil
  def current do
    case Process.get(@key) do
      [%{ctx: ctx} | _] -> ctx
      _ -> nil
    end
  end

  @doc """
  Makes `ctx`, captured with `current/0` in another process, the parent of the spans this
  process opens next; `attach(nil)` clears the context. Returns `:ok`, or
  `{:error, :invalid_context}` for anything else, leaving the context unchanged.

      ctx = Cupel.Context.current()

      Task.async(fn ->
        Cupel.Context.attach(ctx)
        Cupel.span("tool.search", [kind: :tool], fn -> search(query) end)
      end)
  """
  @spec attach(t() | nil) :: :ok | {:error, :invalid_context}
  def attach(nil) do
    Process.delete(@key)
    :ok
  end

  def attach(%__MODULE__{trace_id: trace_id, span_id: span_id} = ctx)
      when is_binary(trace_id) and is_binary(span_id) do
    Process.put(@key, [%{ctx: ctx, fields: nil}])
    :ok
  end

  def attach(_), do: {:error, :invalid_context}

  @doc false
  @spec stack() :: [entry()]
  def stack do
    case Process.get(@key) do
      stack when is_list(stack) -> stack
      _ -> []
    end
  end

  @doc false
  @spec put_stack([entry()]) :: :ok
  def put_stack([]) do
    Process.delete(@key)
    :ok
  end

  def put_stack(stack) do
    Process.put(@key, stack)
    :ok
  end

  # A random lowercase hex id of `bytes` bytes, never all zeros.
  @doc false
  @spec new_id(8 | 16) :: String.t()
  def new_id(bytes) do
    id = bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    if id == String.duplicate("0", bytes * 2), do: new_id(bytes), else: id
  end
end
