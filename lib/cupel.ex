defmodule Cupel do
  @moduledoc """
  LLM tracing and evaluation stored in the host application's own Postgres.

  Add Cupel to your supervision tree:

      children = [
        MyApp.Repo,
        {Cupel, repo: MyApp.Repo}
      ]

  Every option is validated at start; a bad option fails the boot with an error that
  names it. Cupel reads no application environment.

  ## Recording spans

  Wrap a step in `trace/3` (a new trace) or `span/3` (a child of the current span), fill
  the open span with `annotate/1`, or record a finished call with `record_llm_call/1`:

      Cupel.trace("support.reply", [kind: :agent, scope: tenant_id], fn ->
        Cupel.span("llm.chat", [kind: :llm], fn ->
          {:ok, reply} = MyApp.LLM.chat(messages)
          Cupel.annotate(model: reply.model, input_tokens: reply.usage.input, output: reply.text)
          reply
        end)
      end)

  The calling process runs the instance's `:redactors` over each span (see
  `Cupel.Redactor`) and sends the redacted span to the writer; it never waits on the
  database. A span's `started_at` comes from the instance's `:now` option, a 0-arity
  function returning a `DateTime` (default `&DateTime.utc_now/0`).
  The trace follows work handed to another process when that process attaches the context:

      ctx = Cupel.Context.current()
      Task.async(fn -> Cupel.Context.attach(ctx); Cupel.span("tool", [kind: :tool], fun) end)
  """

  use Supervisor

  alias Cupel.Config
  alias Cupel.Context
  alias Cupel.ErrorText
  alias Cupel.InternalError

  @span_fields [
    :model,
    :provider,
    :input,
    :output,
    :input_tokens,
    :output_tokens,
    :cache_read_tokens,
    :cache_write_tokens,
    :cost
  ]
  @kinds [:llm, :tool, :agent, :chain, :retriever, :embedding, :other]

  require Logger

  @typedoc "One span, as every ingest path produces it and the store writes it."
  @type span_map :: %{
          trace_id: String.t(),
          span_id: String.t(),
          parent_span_id: String.t() | nil,
          scope: String.t() | nil,
          kind: atom(),
          name: String.t(),
          model: String.t() | nil,
          provider: String.t() | nil,
          input: term(),
          output: term(),
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          cache_read_tokens: non_neg_integer() | nil,
          cache_write_tokens: non_neg_integer() | nil,
          cost: Decimal.t() | nil,
          status: :ok | :error,
          error: String.t() | nil,
          started_at: DateTime.t(),
          duration_us: non_neg_integer() | nil,
          attributes: map()
        }

  @doc """
  Returns a child spec for a Cupel instance, with id `{Cupel, name}`. `opts[:name]`
  (default `Cupel`) names the instance, so one node may run several.

  The spec is `:transient`: a fault inside Cupel never spends the host supervisor's restart
  intensity. Cupel's work runs in a work tree that restarts itself with backoff (options
  `:max_restarts`, `:max_seconds`, `:restart_backoff_min_ms`, `:restart_backoff_max_ms`,
  `:restart_stable_ms`), and while it is down every span is dropped and the host keeps
  running.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.get(opts, :name, __MODULE__)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @doc """
  Starts a Cupel instance. Validates `opts` (raising `ArgumentError` on a bad option) and
  stores the configuration before any child starts.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    config = Config.validate!(opts)
    Supervisor.start_link(__MODULE__, config, name: config.name)
  end

  @impl Supervisor
  def init(%Config{} = config) do
    :ok = Config.put(config)

    if config.redactors == [] do
      Logger.warning(Cupel.Redactor.no_redactor_warning(), cupel: config.name)
    end

    # one_for_all: a crashed Guardian is restarted together with the work supervisor, so it
    # never finds an old work tree running beside the one it starts. The Guardian starts
    # second, so an orderly stop terminates it before the work tree goes down.
    children = [
      {DynamicSupervisor,
       name: Module.concat(config.name, WorkSupervisor), strategy: :one_for_one},
      {Cupel.Guardian, config: config}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  ## Instrumentation

  @typedoc """
  Options of `trace/3` and `span/3`: `:kind` (default `:chain`), `:scope` and `:instance`
  (inherited from the parent span; default nil and `Cupel`), `:input`, `:model`,
  `:provider`, `:attributes` (a map) and `:sink` (a 1-arity function that receives the
  span map; default the writer of `:instance`).

  A `:scope` is stored as a string: a string as given, an integer or an atom (other than
  `true` and `false`) as `to_string/1` of it, and `nil` as no scope. Any other value (a map,
  a list, a float, a boolean, a tuple) is never replaced by the parent's scope: the span is
  not recorded, `[:cupel, :internal_error]` is emitted with a reason naming the scope, and
  the function still runs. Every `span/3` and `record_llm_call/1` inside that function
  (also in a process that attaches its context) is dropped too, silently, so none of them
  is stored under the enclosing span's scope.
  """
  @type span_opts :: keyword()

  @doc """
  Runs `fun` as the root span of a new trace and returns its value unchanged. The span is
  sent when `fun` returns or fails; a raise, throw or exit is recorded as an error span and
  then propagates with its original stacktrace.

      Cupel.trace("agent.run", [kind: :agent, scope: account_id], fn -> run_agent(input) end)
  """
  @spec trace(String.t(), span_opts(), (-> result)) :: result when result: term()
  def trace(name, opts, fun) when is_function(fun, 0), do: run_span(:trace, name, opts, fun)

  @doc """
  Runs `fun` as a child of the current span (`Cupel.Context.current/0`) and returns its
  value unchanged; with no current span it starts a new trace, as `trace/3` does.

      Cupel.span("tool.lookup_order", [kind: :tool, input: %{"id" => id}], fn ->
        Orders.get(id)
      end)
  """
  @spec span(String.t(), span_opts(), (-> result)) :: result when result: term()
  def span(name, opts, fun) when is_function(fun, 0), do: run_span(:span, name, opts, fun)

  @doc """
  Merges `fields` into the innermost span this process has open: `:model`, `:provider`,
  `:input`, `:output`, `:input_tokens`, `:output_tokens`, `:cache_read_tokens`,
  `:cache_write_tokens` and `:cost` set those fields, any other key but `:status` and
  `:error` goes into the span's attributes under its string name. Returns `:ok`, and does
  nothing outside a span.

      Cupel.annotate(model: "claude-sonnet-4-5", input_tokens: 812, temperature: 0.2)

  `:input_tokens` counts the input the provider bills at its full input price. Tokens read
  from or written to a prompt cache go in `:cache_read_tokens` and `:cache_write_tokens`.
  Anthropic reports the three apart. OpenAI's prompt token count includes the cached ones,
  so subtract them first.

  ## Marking a span failed

  A span is an error when its function raises, throws or exits. A call that returns
  `{:error, reason}` instead marks its span itself:

      case MyApp.LLM.chat(messages) do
        {:ok, reply} -> {:ok, reply}
        {:error, reason} = error ->
          Cupel.annotate(error: reason)
          error
      end

  A non-nil `:error` sets the error text (a string as given, any other term inspected) and
  the status `:error`. `status: :error` alone fails the span without a text, and
  `status: :ok` clears an earlier failure, for a retry that succeeded; with both in one
  call, `:error` wins. The redactors run over the text, but an inspected term can quote your
  data and `DropKeys` does not touch error text: when the reason can carry any, annotate its
  kind (`error: "rate_limited"`). A `:status` other than `:ok`, `:error` or nil goes into the
  attributes. A function that raises is recorded with its exception, whatever was annotated
  before.
  """
  @spec annotate(keyword() | map()) :: :ok
  def annotate(fields) when is_list(fields) or is_map(fields) do
    InternalError.safely(instance_hint(nil), :annotate, :ok, fn ->
      case Context.stack() do
        [%{fields: %{} = current} = entry | rest] ->
          Context.put_stack([%{entry | fields: merge_fields(current, fields)} | rest])

        _ ->
          :ok
      end
    end)
  end

  def annotate(fields),
    do: InternalError.emit(instance_hint(nil), :annotate, :error, {:badarg, fields})

  @doc """
  Records an LLM call that already finished, as one span of kind `:llm`, parented on the
  current span when there is one and a new trace otherwise. `fields` needs `:model`; it
  may carry `:provider`, `:input`, `:output`, `:input_tokens`, `:output_tokens`,
  `:cache_read_tokens`, `:cache_write_tokens` (see `annotate/1`), `:cost`, `:duration_us`
  (default 0), `:started_at` (default now minus the duration), `:error` and
  `:status` (as in `annotate/1`), `:name` (default `"llm"`), `:scope`, `:instance`, `:sink`; any other key goes into the attributes. `:scope` follows the rule of
  `t:span_opts/0`: a value that rule refuses records nothing and emits
  `[:cupel, :internal_error]`. Returns `:ok`, or `{:error, {:missing, :model}}` without
  sending anything.

      Cupel.record_llm_call(%{model: "gpt-5", input_tokens: 120, output_tokens: 40, duration_us: 950_000})
  """
  @spec record_llm_call(map() | keyword()) :: :ok | {:error, {:missing, :model}}
  def record_llm_call(fields) when is_map(fields) or is_list(fields) do
    fields =
      cond do
        is_map(fields) -> fields
        Keyword.keyword?(fields) -> Map.new(fields)
        true -> %{}
      end

    case Map.get(fields, :model) do
      nil ->
        {:error, {:missing, :model}}

      _model ->
        InternalError.safely(instance_hint(fields), :record_llm_call, :ok, fn ->
          send_llm_call(fields)
        end)
    end
  end

  def record_llm_call(_fields), do: {:error, {:missing, :model}}

  @doc """
  Writes the spans the writer of `instance` (default `Cupel`) still buffers, and returns
  `:ok` when its buffer is empty, or when an insert failed (the batch stays buffered and is
  retried with backoff). Call it before a script, a release task or a short-lived machine
  exits, which would otherwise lose up to one flush interval of spans.

  Returns `{:error, :not_running}` when the instance's writer is not running, and
  `{:error, :timeout}` when `timeout` (milliseconds or `:infinity`, default 5,000) passes
  first; each insert is bounded by `writer_insert_timeout_ms` either way.

      Cupel.flush()
      Cupel.flush(MyApp.Cupel, 30_000)
  """
  @spec flush(atom(), timeout()) :: :ok | {:error, :not_running | :timeout}
  def flush(instance \\ __MODULE__, timeout \\ 5_000)
      when is_atom(instance) and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    Cupel.Writer.flush(Module.concat(instance, "Writer"), timeout)
  end

  defp send_llm_call(fields) do
    case Context.current() do
      # Inside a span refused for its scope: the refusal was already reported.
      %Context{dropped: true} ->
        :ok

      parent ->
        case inherit(fields, parent) do
          {:ok, scope, instance} ->
            send_llm_call(fields, parent, scope, instance)

          {:error, reason, instance} ->
            InternalError.emit(instance, :record_llm_call, :error, reason)
        end
    end
  end

  defp send_llm_call(fields, parent, scope, instance) do
    duration_us = non_neg_int(Map.get(fields, :duration_us))

    started_at =
      case Map.get(fields, :started_at) do
        %DateTime{} = at -> at
        _ -> DateTime.add(now(instance), -duration_us, :microsecond)
      end

    {outcome, fields} = Map.split(fields, [:status, :error])
    known = @span_fields ++ [:duration_us, :started_at, :name, :scope, :instance, :sink]

    span =
      fields
      |> Map.take(@span_fields)
      |> Map.merge(%{
        trace_id: if(parent, do: parent.trace_id, else: Context.new_id(16)),
        span_id: Context.new_id(8),
        parent_span_id: parent && parent.span_id,
        scope: scope,
        kind: :llm,
        name: to_string(Map.get(fields, :name, "llm")),
        status: :ok,
        error: nil,
        started_at: started_at,
        duration_us: duration_us,
        attributes: fields |> Map.drop(known) |> string_keys()
      })
      |> merge_outcome(outcome)

    deliver(span, Map.get(fields, :sink), instance)
  end

  # The host's fun runs outside the rescue boundary, so its raise, throw or exit leaves with
  # its own stacktrace; opening and closing the span run inside it, so a fault in Cupel's
  # bookkeeping drops the span, emits [:cupel, :internal_error] and never reaches the host.
  defp run_span(function, name, opts, fun) do
    case open_span(function, name, opts) do
      {:ok, run} ->
        try do
          result = fun.()
          close_span(run, :ok)
          result
        catch
          kind, reason ->
            stacktrace = __STACKTRACE__
            close_span(run, {:error, kind, reason, stacktrace})
            :erlang.raise(kind, reason, stacktrace)
        end

      {:dropped, previous} ->
        try do
          fun.()
        after
          Context.put_stack(previous)
        end

      :error ->
        fun.()
    end
  end

  # A span whose given :scope is refused is not recorded, and neither is any span/3 or
  # record_llm_call/1 under it: a dropped context is pushed for the duration of fun, so its
  # children never fall back to the enclosing span's scope (another tenant's). Under a
  # dropped context they stay silent; the refusal was reported once.
  defp open_span(function, name, opts) do
    InternalError.safely(instance_hint(opts), function, :error, fn ->
      # trace/3 never takes a parent, so only span/3 is dropped under a dropped context.
      open_checked(function, name, opts, if(function == :span, do: Context.current()))
    end)
  end

  defp open_checked(_function, _name, _opts, %Context{dropped: true}), do: :error

  defp open_checked(function, name, opts, parent) do
    case inherit(Map.new(opts), parent) do
      {:ok, scope, instance} ->
        push_span(function, name, opts, parent, scope, instance)

      {:error, reason, instance} ->
        InternalError.emit(instance, function, :error, reason)
        previous = Context.stack()

        dropped = %Context{
          trace_id: Context.new_id(16),
          span_id: Context.new_id(8),
          instance: instance,
          dropped: true
        }

        :ok = Context.put_stack([%{ctx: dropped, fields: nil} | previous])
        {:dropped, previous}
    end
  end

  defp push_span(function, name, opts, parent, scope, instance) do
    trace_id = if parent, do: parent.trace_id, else: Context.new_id(16)

    ctx = %Context{
      trace_id: trace_id,
      span_id: Context.new_id(8),
      scope: scope,
      instance: instance
    }

    previous = Context.stack()
    :ok = Context.put_stack([%{ctx: ctx, fields: %{}} | previous])

    {:ok,
     %{
       function: function,
       name: name,
       opts: opts,
       parent: parent,
       ctx: ctx,
       previous: previous,
       started_at: now(instance),
       started: System.monotonic_time()
     }}
  end

  defp close_span(%{ctx: ctx, previous: previous} = run, outcome) do
    annotated =
      case Context.stack() do
        [%{ctx: ^ctx, fields: %{} = fields} | _] -> fields
        _ -> %{}
      end

    :ok = Context.put_stack(previous)

    InternalError.safely(ctx.instance, run.function, :ok, fn ->
      run |> build_span(outcome, annotated) |> deliver(Keyword.get(run.opts, :sink), ctx.instance)
    end)
  end

  defp build_span(run, outcome, annotated) do
    %{name: name, opts: opts, parent: parent, ctx: ctx} = run
    %{started_at: started_at, started: started} = run

    duration_us =
      System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)

    # A raise, throw or exit is merged over whatever annotate/1 said about the outcome.
    {failure, error_attrs} =
      case outcome do
        :ok ->
          {%{}, %{}}

        {:error, kind, reason, stacktrace} ->
          {%{
             status: :error,
             error: ErrorText.banner(kind, reason, stacktrace, host_app(ctx.instance))
           }, %{"exception.stacktrace" => ErrorText.stacktrace(stacktrace)}}
      end

    base = %{
      trace_id: ctx.trace_id,
      span_id: ctx.span_id,
      parent_span_id: parent && parent.span_id,
      scope: ctx.scope,
      kind: kind(Keyword.get(opts, :kind)),
      name: to_string(name),
      model: nil,
      provider: nil,
      input: nil,
      output: nil,
      input_tokens: nil,
      output_tokens: nil,
      cache_read_tokens: nil,
      cache_write_tokens: nil,
      cost: nil,
      status: :ok,
      error: nil,
      started_at: started_at,
      duration_us: max(duration_us, 0),
      attributes: opts |> Keyword.get(:attributes, %{}) |> string_keys()
    }

    base
    |> Map.merge(Map.new(Keyword.take(opts, [:input, :model, :provider])))
    |> merge_fields(annotated)
    |> Map.merge(failure)
    |> Map.update!(:attributes, &Map.merge(&1, error_attrs))
  end

  # The instance a fault is reported under before the options are validated: opts[:instance]
  # when it is a name, else the current span's, else Cupel. Never raises.
  defp instance_hint(%{} = fields), do: hint(Map.get(fields, :instance))

  defp instance_hint(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: hint(Keyword.get(opts, :instance)), else: hint(nil)
  end

  defp instance_hint(_), do: hint(nil)

  defp hint(instance) when is_atom(instance) and instance not in [nil, true, false],
    do: instance

  defp hint(_) do
    case Context.current() do
      %Context{instance: instance} when is_atom(instance) -> instance
      _ -> __MODULE__
    end
  end

  # :scope and :instance come from the options when given, else from the parent context.
  # A given scope that cannot be stored is {:error, reason}: the caller drops the span and
  # reports it, rather than recording it under the parent's scope (another tenant's).
  defp inherit(fields, parent) do
    instance = instance(fields, parent)

    case scope(fields, parent) do
      {:ok, scope} -> {:ok, scope, instance}
      {:error, reason} -> {:error, reason, instance}
    end
  end

  defp scope(fields, parent) do
    case Map.fetch(fields, :scope) do
      :error -> {:ok, parent && parent.scope}
      {:ok, scope} when is_binary(scope) or is_nil(scope) -> {:ok, scope}
      {:ok, scope} when is_integer(scope) -> {:ok, Integer.to_string(scope)}
      {:ok, scope} when is_atom(scope) and not is_boolean(scope) -> {:ok, Atom.to_string(scope)}
      {:ok, scope} -> {:error, {:invalid_scope, scope}}
    end
  end

  defp instance(fields, parent) do
    case Map.get(fields, :instance) do
      instance when is_atom(instance) and instance not in [nil, true, false] -> instance
      _ when is_nil(parent) -> Cupel
      _ -> parent.instance
    end
  end

  # Known span fields replace the span's, every other key goes into its attributes. The
  # outcome (:status, :error) is read from the whole call, so its keys' order never matters.
  defp merge_fields(span, fields) do
    {outcome, fields} = fields |> Map.new() |> Map.split([:status, :error])

    span
    |> merge_outcome(outcome)
    |> merge_known(fields)
  end

  # The :error wins; a :status that is not an outcome is still kept as an attribute.
  defp merge_outcome(span, %{error: reason} = outcome) when not is_nil(reason) do
    span
    |> merge_outcome(Map.delete(outcome, :error))
    |> Map.merge(%{status: :error, error: given_error(reason)})
  end

  defp merge_outcome(span, %{status: :error}), do: Map.put(span, :status, :error)
  defp merge_outcome(span, %{status: :ok}), do: Map.merge(span, %{status: :ok, error: nil})

  # Not an outcome (an HTTP status code): an attribute, as any other key.
  defp merge_outcome(span, %{status: status}) when not is_nil(status),
    do: merge_known(span, %{status: status})

  defp merge_outcome(span, _outcome), do: span

  defp given_error(text) when is_binary(text), do: text
  defp given_error(reason), do: inspect(reason)

  defp merge_known(span, fields) do
    Enum.reduce(fields, span, fn
      {:attributes, %{} = attrs}, acc ->
        Map.update(acc, :attributes, string_keys(attrs), &Map.merge(&1, string_keys(attrs)))

      {key, value}, acc when key in @span_fields ->
        Map.put(acc, key, value)

      {key, value}, acc ->
        Map.update(
          acc,
          :attributes,
          %{to_string(key) => value},
          &Map.put(&1, to_string(key), value)
        )
    end)
  end

  # Runs inside the caller's InternalError.safely/4, which reports a failing sink.
  defp deliver(span, sink, instance) do
    sink = if is_function(sink, 1), do: sink, else: default_sink(instance)
    sink.(span)
    :ok
  end

  # The writer of the span's instance. enqueue/2 reads the instance's configuration and runs
  # its redactors and bounds here, in the caller's process.
  defp default_sink(instance) do
    fn span ->
      Cupel.Writer.enqueue(span, instance: instance, server: Module.concat(instance, "Writer"))
    end
  end

  defp kind(kind) when kind in @kinds, do: kind
  defp kind(_), do: :chain

  defp string_keys(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp string_keys(_), do: %{}

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(_), do: 0

  # The application of the instance's repo, whose code may write a failure's text
  # (Cupel.ErrorText); nil, so no text is kept, for an instance not started.
  defp host_app(instance) do
    case Config.fetch(instance) do
      {:ok, config} -> ErrorText.host_app(config)
      :error -> nil
    end
  end

  # The instance's :now clock (Cupel.Config); the system clock for an instance not started.
  defp now(instance) do
    case Config.fetch(instance) do
      {:ok, %Config{now: now}} -> now.()
      :error -> DateTime.utc_now()
    end
  end
end
