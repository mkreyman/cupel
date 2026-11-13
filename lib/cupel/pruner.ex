defmodule Cupel.Pruner do
  @moduledoc false

  # Retention: deletes cupel_spans rows older than the configured age, a bounded batch per
  # statement. One process per Cupel instance on every node; it holds only its timer and
  # recomputes the cutoff from the clock each run, so a restart loses nothing. Two nodes
  # pruning at once share the rows: each batch locks its rows FOR UPDATE SKIP LOCKED.
  #
  # Pruning is by started_at only, so a trace straddling the cutoff keeps its newer spans
  # (see US-1.9's technical notes for why no trace-aware rule).

  use GenServer

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Span

  @batch_size 5_000
  @timeout 15_000

  @type result :: {:ok, %{deleted: non_neg_integer(), batches: non_neg_integer()}}

  @doc """
  Deletes every span in `opts[:prefix]` (default `"public"`) with `started_at` before
  `opts[:cutoff]`, at most `opts[:batch_size]` rows (default 5,000) per statement under
  `opts[:timeout]` (default 15,000 ms), until a statement deletes fewer than a batch.

  Emits `[:cupel, :pruner, :run]` once, under `opts[:name]` (default `Cupel`). A database
  failure stops the run and returns `{:error, exception}`; the event reports it with the
  rows deleted so far. Nothing raises because of the database.
  """
  @spec prune(module(), keyword()) :: result() | {:error, Exception.t()}
  def prune(repo, opts) do
    %DateTime{} = cutoff = Keyword.fetch!(opts, :cutoff)
    name = Keyword.get(opts, :name, Cupel)

    batch = %{
      repo: repo,
      cutoff: cutoff,
      size: Keyword.get(opts, :batch_size, @batch_size),
      repo_opts: [
        prefix: Keyword.get(opts, :prefix, "public"),
        timeout: Keyword.get(opts, :timeout, @timeout)
      ]
    }

    started = System.monotonic_time()
    {result, counts} = run_batches(batch, %{deleted: 0, batches: 0})

    :telemetry.execute(
      [:cupel, :pruner, :run],
      Map.put(counts, :duration, System.monotonic_time() - started),
      %{name: name, cutoff: cutoff, result: result}
    )

    case result do
      :ok -> {:ok, counts}
      {:error, _} = error -> error
    end
  end

  defp run_batches(batch, counts) do
    case delete_batch(batch) do
      {:ok, deleted} ->
        counts = %{deleted: counts.deleted + deleted, batches: counts.batches + 1}
        if deleted < batch.size, do: {:ok, counts}, else: run_batches(batch, counts)

      {:error, _} = error ->
        {error, counts}
    end
  end

  # One statement: the batch's rows are chosen through cupel_spans_started_at_index and
  # locked, skipping rows another pruner holds, then deleted. The subquery runs in the same
  # prefix as the delete.
  defp delete_batch(%{repo: repo, cutoff: cutoff, size: size, repo_opts: repo_opts}) do
    ids =
      from(x in Span,
        where: x.started_at < ^cutoff,
        select: %{trace_id: x.trace_id, span_id: x.span_id},
        limit: ^size,
        lock: "FOR UPDATE SKIP LOCKED"
      )

    # A MATERIALIZED CTE runs once per statement. As a plain subquery, a nested-loop plan
    # rescans it per outer row, and each rescan of LIMIT ... SKIP LOCKED skips the rows this
    # statement already deleted and returns the next ones: one "batch" then deletes them all.
    query =
      from(s in Span,
        join: d in "cupel_prune_ids",
        on: s.trace_id == d.trace_id and s.span_id == d.span_id
      )
      |> with_cte("cupel_prune_ids", as: ^ids, materialized: true)

    {deleted, _} = repo.delete_all(query, repo_opts)
    {:ok, deleted}
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, e}

    e in RuntimeError ->
      # A host repo that is not started (down or restarting) raises this.
      if String.starts_with?(e.message, "could not lookup Ecto repo"),
        do: {:error, e},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, reason -> {:error, DBConnection.ConnectionError.exception(inspect(reason))}
  end

  ## Process

  @doc """
  Starts the pruner of the instance whose `%Cupel.Config{}` is `opts[:config]`. Options:
  `:name` (default `Module.concat(config.name, Pruner)`), `:now` (a 0-arity clock, default
  `&DateTime.utc_now/0`), `:send_after` (default `&Process.send_after/3`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    %Config{} = config = Keyword.fetch!(opts, :config)
    name = Keyword.get(opts, :name, Module.concat(config.name, Pruner))
    GenServer.start_link(__MODULE__, Keyword.put(opts, :config, config), name: name)
  end

  @impl GenServer
  def init(opts) do
    config = Keyword.fetch!(opts, :config)

    state = %{
      config: config,
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
      timer: nil
    }

    {:ok, schedule(state, config.prune_initial_delay)}
  end

  @impl GenServer
  def handle_info(:prune, %{config: config} = state) do
    {n, unit} = config.retention

    # The result is already reported by prune/2's :run event; either way the next run is
    # scheduled, so a database outage never spends the supervisor's restart intensity.
    _ =
      prune(config.repo,
        cutoff: DateTime.add(state.now.(), -n, unit),
        prefix: config.prefix,
        name: config.name
      )

    {:noreply, schedule(state, config.prune_interval)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: state.send_after.(self(), :prune, delay)}
  end
end
