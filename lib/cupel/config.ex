defmodule Cupel.Config do
  @moduledoc false

  # The validated configuration of one Cupel instance. Every setting arrives as an option
  # on the child spec, the router macro or the function call; Cupel never reads the
  # application environment. Each story adds its keys to @schema and to the struct.

  @schema [
    name: [type: :atom, default: Cupel],
    repo: [type: :module, required: true],
    # A plain schema name (Cupel.Migration.prefix?/1), since it is interpolated into SQL.
    prefix: [type: :prefix, default: "public"],
    # US-1.10: the dashboard's query timeout (ms) and the store it reads through.
    dashboard_query_timeout: [type: :pos_integer, default: 5_000],
    dashboard_store: [type: :module, default: Cupel.Store],
    redactors: [type: :redactors, default: []],
    retention: [type: :retention, default: {30, :day}],
    prune_interval: [type: :pos_integer, default: 3_600_000],
    prune_initial_delay: [type: :pos_integer, default: 60_000],
    writer_batch_size: [type: :pos_integer, default: 100],
    writer_flush_interval_ms: [type: :pos_integer, default: 1_000],
    writer_buffer_size: [type: :pos_integer, default: 10_000],
    writer_insert_timeout_ms: [type: :pos_integer, default: 15_000],
    writer_backoff_min_ms: [type: :pos_integer, default: 1_000],
    writer_backoff_max_ms: [type: :pos_integer, default: 30_000],
    prices: [type: :prices, default: %{}],
    # US-1.18: crash isolation. Each stored field is bounded; the work tree restarts at most
    # max_restarts times in max_seconds, then the Guardian restarts it with backoff.
    max_field_bytes: [type: :pos_integer, default: 65_536],
    # The writer's buffer, by the bytes it counts itself (:erlang.external_size/1 of each
    # buffered span, and of the batch in flight), so large off-heap binaries count too. The
    # spans sent to the writer and not yet taken in are bounded by the same number
    # (writer_bytes below), so one instance holds at most about twice this (hardening #11
    # items 9 and 12, #12 review 13).
    max_writer_bytes: [type: :pos_integer, default: 33_554_432],
    # One span, by :erlang.external_size/1 after redaction and the max_field_bytes bound
    # (hardening #11 item 11).
    max_span_bytes: [type: :pos_integer, default: 1_048_576],
    max_restarts: [type: :non_neg_integer, default: 3],
    max_seconds: [type: :pos_integer, default: 5],
    restart_backoff_min_ms: [type: :pos_integer, default: 1_000],
    restart_backoff_max_ms: [type: :pos_integer, default: 300_000],
    restart_stable_ms: [type: :pos_integer, default: 60_000],
    restart_send_after: [type: {:fun, 3}, default: &Process.send_after/3],
    restart_rand: [type: {:fun, 1}, default: &:rand.uniform/1],
    # US-1.19: the MCP endpoint. Span content stays out of tool results unless enabled,
    # and every result is capped in bytes.
    mcp_include_content: [type: :boolean, default: false],
    mcp_max_result_bytes: [type: :pos_integer, default: 32_768],
    # #10: the repo the dev tool query_sql reads through, nil for :repo. It logs in as a role
    # that can read Cupel's tables only, so PostgreSQL refuses the rest.
    query_sql_repo: [type: :optional_module, default: nil],
    # US-1.14: an eval run's examples in flight at once, and each one's timeout (task and
    # scorers together).
    eval_concurrency: [type: :pos_integer, default: 4],
    eval_timeout_ms: [type: :pos_integer, default: 60_000],
    # The instance's clock, read wherever Cupel stamps or compares a time.
    now: [type: {:fun, 0}, default: &DateTime.utc_now/0]
  ]

  @keys Keyword.keys(@schema)

  # writer_bytes is no option: validate!/1 sets it to a fresh :counters ref, the bytes sent
  # to the instance's writer and not yet taken in (hardening #11 item 9). Callers of
  # Cupel.Writer.enqueue/2 add to it and the writer subtracts, so the overload gate counts
  # off-heap binaries, which Process.info(:memory) does not.
  defstruct Enum.map(@schema, fn {key, spec} -> {key, Keyword.get(spec, :default)} end) ++
              [writer_bytes: nil]

  @type t :: %__MODULE__{
          name: atom(),
          repo: module(),
          prefix: String.t(),
          dashboard_query_timeout: pos_integer(),
          dashboard_store: module(),
          redactors: [{module(), keyword()}],
          retention: {pos_integer(), :day | :hour | :minute},
          prune_interval: pos_integer(),
          prune_initial_delay: pos_integer(),
          writer_batch_size: pos_integer(),
          writer_flush_interval_ms: pos_integer(),
          writer_buffer_size: pos_integer(),
          writer_insert_timeout_ms: pos_integer(),
          writer_backoff_min_ms: pos_integer(),
          writer_backoff_max_ms: pos_integer(),
          prices: Cupel.Cost.prices(),
          max_field_bytes: pos_integer(),
          max_writer_bytes: pos_integer(),
          max_span_bytes: pos_integer(),
          max_restarts: non_neg_integer(),
          max_seconds: pos_integer(),
          restart_backoff_min_ms: pos_integer(),
          restart_backoff_max_ms: pos_integer(),
          restart_stable_ms: pos_integer(),
          restart_send_after: (pid(), term(), non_neg_integer() -> term()),
          restart_rand: (pos_integer() -> pos_integer()),
          mcp_include_content: boolean(),
          mcp_max_result_bytes: pos_integer(),
          query_sql_repo: module() | nil,
          eval_concurrency: pos_integer(),
          eval_timeout_ms: pos_integer(),
          now: (-> DateTime.t()),
          writer_bytes: :counters.counters_ref() | nil
        }

  @type type ::
          :module
          | :optional_module
          | :atom
          | :string
          | :boolean
          | :pos_integer
          | :non_neg_integer
          | {:list, type()}
          | {:in, [term()]}
          | {:fun, non_neg_integer()}
          | :prefix
          | :redactors
          | :retention
          | :prices

  @doc "The keys every configuration accepts."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc """
  Validates `opts` and returns a `%Cupel.Config{}`, filling every key not given with its
  default, with a new writer byte counter. Raises `ArgumentError` naming the option on an
  unknown key, a missing required key or a value of the wrong type, and on an Ecto repo
  whose adapter is not `Ecto.Adapters.Postgres`.
  """
  @spec validate!(keyword()) :: t()
  def validate!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "Cupel options must be a keyword list, got: #{inspect(opts)}"
    end

    Enum.each(opts, fn {key, _} ->
      unless Keyword.has_key?(@schema, key) do
        raise ArgumentError, "unknown Cupel option #{inspect(key)}"
      end
    end)

    Enum.each(@schema, fn {key, spec} ->
      if spec[:required] && !Keyword.has_key?(opts, key), do: raise_missing(key)
    end)

    Enum.each(opts, fn {key, value} -> check_type!(key, value, @schema[key][:type]) end)
    check_adapter!(Keyword.fetch!(opts, :repo))
    if reader = opts[:query_sql_repo], do: check_adapter!(reader)

    opts = Enum.map(opts, fn {key, value} -> {key, normalize(key, value)} end)

    # Not :write_concurrency: Cupel.Writer's gate adds and then reads, which needs reads
    # that see every add before them (hardening #12 review 4).
    struct!(__MODULE__, [writer_bytes: :counters.new(1, [])] ++ opts)
  end

  def validate!(opts) do
    raise ArgumentError, "Cupel options must be a keyword list, got: #{inspect(opts)}"
  end

  @doc """
  Stores `config` under `{Cupel.Config, config.name}`. The only `:persistent_term` write in
  the package, called from `Cupel.init/1` before any child starts.
  """
  @spec put(t()) :: :ok
  def put(%__MODULE__{name: name} = config) do
    key = {__MODULE__, name}

    # Skip a write of an equal struct, so the persistent_term global GC only runs when the
    # configuration changed. Each start_link validates anew and so carries a new
    # writer_bytes counter, which the writer started with it shares: an instance restarted
    # by its host's supervisor writes once.
    case :persistent_term.get(key, nil) do
      ^config -> :ok
      _ -> :persistent_term.put(key, config)
    end
  end

  @doc "Returns the configuration of the instance started as `Cupel`."
  @spec get() :: t()
  def get, do: get(Cupel)

  @doc """
  Returns the configuration of the instance started under `name`. Raises `RuntimeError`
  when no instance was started under that name.
  """
  @spec get(atom()) :: t()
  def get(name) do
    case fetch(name) do
      {:ok, config} ->
        config

      :error ->
        raise "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."
    end
  end

  @doc "Returns `{:ok, config}` for a started instance, `:error` otherwise. Never raises."
  @spec fetch(atom()) :: {:ok, t()} | :error
  def fetch(name) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      %__MODULE__{} = config -> {:ok, config}
      _ -> :error
    end
  end

  defp raise_missing(:repo) do
    raise ArgumentError,
          "Cupel needs :repo, the Ecto repo it writes to, for example {Cupel, repo: MyApp.Repo}"
  end

  defp raise_missing(key), do: raise(ArgumentError, "Cupel needs #{inspect(key)}")

  # Cupel's SQL (jsonb, ON CONFLICT, MATERIALIZED, DO blocks) is Postgres only (hardening
  # #11 item 15). Only a loaded Ecto repo is asked: a module that is not loaded, or does not
  # export __adapter__/0 (a test double), is left to fail at its first query as before.
  defp check_adapter!(repo) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) do
      case repo.__adapter__() do
        Ecto.Adapters.Postgres ->
          :ok

        adapter ->
          raise ArgumentError,
                "Cupel needs a Postgres repo: #{inspect(repo)} uses #{inspect(adapter)}, " <>
                  "and Cupel's tables and queries need Ecto.Adapters.Postgres"
      end
    end
  end

  defp check_type!(key, value, type) do
    unless valid?(value, type) do
      raise ArgumentError,
            "Cupel option #{inspect(key)} must be #{describe(type)}, got: #{inspect(value)}"
    end
  end

  defp valid?(value, :module), do: is_atom(value) and not is_nil(value) and not is_boolean(value)
  defp valid?(value, :optional_module), do: is_nil(value) or valid?(value, :module)
  defp valid?(value, :atom), do: is_atom(value) and value not in [nil, true, false]
  defp valid?(value, :string), do: is_binary(value)
  defp valid?(value, :boolean), do: is_boolean(value)
  defp valid?(value, :pos_integer), do: is_integer(value) and value > 0
  defp valid?(value, :non_neg_integer), do: is_integer(value) and value >= 0
  defp valid?(value, {:list, t}), do: is_list(value) and Enum.all?(value, &valid?(&1, t))
  defp valid?(value, {:in, values}), do: value in values
  defp valid?(value, {:fun, arity}), do: is_function(value, arity)
  defp valid?(value, :prefix), do: Cupel.Migration.prefix?(value)

  defp valid?(value, :prices),
    do: is_map(value) and not is_struct(value) and Enum.all?(Map.keys(value), &is_binary/1)

  defp valid?(value, :redactors) do
    is_list(value) and
      Enum.all?(value, fn
        {module, opts} -> valid?(module, :module) and is_list(opts) and Keyword.keyword?(opts)
        module -> valid?(module, :module)
      end)
  end

  defp valid?({n, unit}, :retention),
    do: valid?(n, :pos_integer) and unit in [:day, :hour, :minute]

  defp valid?(_value, :retention), do: false

  # Turns each validated value into the shape the struct holds. A redactor entry becomes
  # {module, opts} (a bare module gets []), and its module must be loaded and export redact/2,
  # so a typo fails the boot instead of every span at write time.
  defp normalize(:redactors, redactors) do
    Enum.map(redactors, fn entry ->
      {module, opts} =
        case entry do
          {module, opts} -> {module, opts}
          module -> {module, []}
        end

      unless Code.ensure_loaded?(module) and function_exported?(module, :redact, 2) do
        raise ArgumentError, "Cupel redactor #{inspect(module)} does not define redact/2"
      end

      {module, opts}
    end)
  end

  # Each price becomes a Decimal (USD per 1M tokens); anything else names its model.
  defp normalize(:prices, prices) do
    Map.new(prices, fn {model, entry} -> {model, normalize_price!(model, entry)} end)
  end

  defp normalize(_key, value), do: value

  defp normalize_price!(model, %{input: input, output: output} = entry) do
    with {:ok, input} <- to_price(input),
         {:ok, output} <- to_price(output),
         {:ok, cache} <- cache_prices(entry) do
      Map.merge(cache, %{input: input, output: output})
    else
      _ -> raise_price!(model, entry)
    end
  end

  defp normalize_price!(model, entry), do: raise_price!(model, entry)

  # :cache_read and :cache_write are optional; one that is given must be a price.
  defp cache_prices(entry) do
    Enum.reduce_while([:cache_read, :cache_write], {:ok, %{}}, fn key, {:ok, acc} ->
      with {:ok, given} <- Map.fetch(entry, key), {:ok, price} <- to_price(given) do
        {:cont, {:ok, Map.put(acc, key, price)}}
      else
        :error when is_map_key(entry, key) -> {:halt, :error}
        :error -> {:cont, {:ok, acc}}
      end
    end)
  end

  defp to_price(%Decimal{} = d), do: finite_non_negative(d)
  defp to_price(n) when is_integer(n), do: finite_non_negative(Decimal.new(n))

  defp to_price(s) when is_binary(s) do
    case Decimal.parse(s) do
      {d, ""} -> finite_non_negative(d)
      _ -> :error
    end
  end

  defp to_price(_), do: :error

  defp finite_non_negative(d) do
    if Decimal.inf?(d) or Decimal.nan?(d) or Decimal.negative?(d), do: :error, else: {:ok, d}
  end

  defp raise_price!(model, entry) do
    raise ArgumentError,
          "Cupel :prices for #{inspect(model)}: input and output (and cache_read and " <>
            "cache_write, when given) must be non-negative Decimals, integers or decimal " <>
            "strings (USD per 1M tokens), got: #{inspect(entry)}"
  end

  defp describe(:module), do: "a module"
  defp describe(:optional_module), do: "a module or nil"
  defp describe(:atom), do: "an atom other than nil, true or false"
  defp describe(:string), do: "a string"
  defp describe(:boolean), do: "a boolean"
  defp describe(:pos_integer), do: "a positive integer"
  defp describe(:non_neg_integer), do: "a non-negative integer"
  defp describe({:list, t}), do: "a list of #{plural(t)}"
  defp describe({:in, values}), do: "one of #{inspect(values)}"
  defp describe({:fun, arity}), do: "a function of arity #{arity}"

  defp describe(:prefix),
    do: "a schema name matching #{Cupel.Migration.prefix_format()}"

  defp describe(:prices), do: "a map of model name strings to %{input: price, output: price}"
  defp describe(:redactors), do: "a list of modules or {module, keyword} tuples"

  defp describe(:retention),
    do: "{n, unit} with n a positive integer and unit :day, :hour or :minute"

  defp plural(:module), do: "modules"
  defp plural(:atom), do: "atoms"
  defp plural(:string), do: "strings"
  defp plural(:boolean), do: "booleans"
  defp plural(:pos_integer), do: "positive integers"
  defp plural(:non_neg_integer), do: "non-negative integers"
  defp plural(t), do: "values that are #{describe(t)}"
end
