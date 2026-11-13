defmodule Cupel.Pruner do
  @moduledoc false

  # Retention: deletes cupel_spans rows older than the configured age, a bounded batch per
  # statement. One process per Cupel instance on every node; it holds only its timer and
  # recomputes the cutoff from the clock each run, so a restart loses nothing. Two nodes
  # pruning at once share the rows: each batch locks its rows FOR UPDATE SKIP LOCKED.
  #
  # A run stops after :max_batches statements. When rows may be left (the last batch was
  # full), the next run comes after :continue_after instead of :prune_interval, so a backlog
  # (retention lowered from 30 days to 1 on a large table) is worked off in paced steps
  # rather than in one unbroken loop of deletes.
  #
  # Pruning is by started_at only, so a trace straddling the cutoff keeps its newer spans
  # (see US-1.9's technical notes for why no trace-aware rule).

  use GenServer

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Span
  alias Cupel.Store

  @batch_size 5_000
  @timeout 15_000
  # The process's pace through a backlog: 10 batches (50,000 rows at the default size) per
  # run, then a 5 s pause.
  @max_batches 10
  @continue_after 5_000

  @type counts :: %{deleted: non_neg_integer(), batches: non_neg_integer(), more: boolean()}
  @type result :: {:ok, counts()} | {:error, :timeout | :unavailable}

  @doc """
  Deletes spans in `opts[:prefix]` (default `"public"`) with `started_at` before
  `opts[:cutoff]`, at most `opts[:batch_size]` rows (default 5,000) per statement under
  `opts[:timeout]` (default 15,000 ms), until a statement deletes fewer than a batch or
  `opts[:max_batches]` statements (default `:infinity`) have run. `more: true` in the result
  says the run stopped at `max_batches` after a full batch, so rows may be left.

  Every statement passes `log: false` and `telemetry_options: [cupel: true]`, so it is not
  logged as a host query and a telemetry handler can tell it apart.

  Emits `[:cupel, :pruner, :run]` once, under `opts[:name]` (default `Cupel`), with
  measurements `deleted`, `batches` and `duration` and metadata `name`, `cutoff`, `result`
  and `more`. A database failure stops the run and returns `{:error, :timeout}` or
  `{:error, :unavailable}` (as `Cupel.Store` does); the event reports it with the rows
  deleted so far. Nothing raises because of the database.
  """
  @spec prune(module(), keyword()) :: result()
  def prune(repo, opts) do
    %DateTime{} = cutoff = Keyword.fetch!(opts, :cutoff)
    name = Keyword.get(opts, :name, Cupel)

    batch = %{
      repo: repo,
      cutoff: cutoff,
      size: Keyword.get(opts, :batch_size, @batch_size),
      max_batches: Keyword.get(opts, :max_batches, :infinity),
      repo_opts: [
        prefix: Keyword.get(opts, :prefix, "public"),
        timeout: Keyword.get(opts, :timeout, @timeout),
        log: false,
        telemetry_options: [cupel: true]
      ]
    }

    started = System.monotonic_time()
    {result, counts} = run_batches(batch, %{deleted: 0, batches: 0, more: false})

    :telemetry.execute(
      [:cupel, :pruner, :run],
      counts
      |> Map.take([:deleted, :batches])
      |> Map.put(:duration, System.monotonic_time() - started),
      %{name: name, cutoff: cutoff, result: result, more: counts.more}
    )

    case result do
      :ok -> {:ok, counts}
      {:error, _} = error -> error
    end
  end

  defp run_batches(batch, counts) do
    case Store.guard(fn -> delete_batch(batch) end) do
      {:ok, deleted} ->
        counts = %{counts | deleted: counts.deleted + deleted, batches: counts.batches + 1}

        cond do
          deleted < batch.size -> {:ok, counts}
          counts.batches >= batch.max_batches -> {:ok, %{counts | more: true}}
          true -> run_batches(batch, counts)
        end

      {:error, _} = error ->
        {error, counts}
    end
  end

  # One statement: the batch's rows are chosen through cupel_spans_started_at_index and
  # locked, skipping rows another pruner holds, then deleted. The subquery runs in the same
  # prefix as the delete. Run through Store.guard/1, so a database failure, a repo that is
  # not started and a process with no sandbox connection are errors, not raises.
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
    # MATERIALIZED needs PostgreSQL 12, Cupel's floor.
    query =
      from(s in Span,
        join: d in "cupel_prune_ids",
        on: s.trace_id == d.trace_id and s.span_id == d.span_id
      )
      |> with_cte("cupel_prune_ids", as: ^ids, materialized: true)

    {deleted, _} = repo.delete_all(query, repo_opts)
    {:ok, deleted}
  end

  ## Process

  @doc """
  Starts the pruner of the instance whose `%Cupel.Config{}` is `opts[:config]`. Options:
  `:name` (default `Module.concat(config.name, Pruner)`), `:now` (a 0-arity clock, default
  `config.now`), `:send_after` (default `&Process.send_after/3`), `:batch_size` (default
  5,000), `:max_batches` per run (default 10) and `:continue_after` (ms before the next run
  when a run stopped at `:max_batches`, default 5,000).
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
      now: Keyword.get(opts, :now, config.now),
      send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
      batch_size: Keyword.get(opts, :batch_size, @batch_size),
      max_batches: Keyword.get(opts, :max_batches, @max_batches),
      continue_after: Keyword.get(opts, :continue_after, @continue_after),
      timer: nil
    }

    {:ok, schedule(state, config.prune_initial_delay)}
  end

  @impl GenServer
  def handle_info(:prune, %{config: config} = state) do
    {n, unit} = config.retention

    # The result is already reported by prune/2's :run event; either way the next run is
    # scheduled, so a database outage never spends the supervisor's restart intensity.
    result =
      prune(config.repo,
        cutoff: DateTime.add(state.now.(), -n, unit),
        prefix: config.prefix,
        name: config.name,
        batch_size: state.batch_size,
        max_batches: state.max_batches
      )

    delay =
      case result do
        {:ok, %{more: true}} -> state.continue_after
        _ -> config.prune_interval
      end

    {:noreply, schedule(state, delay)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: state.send_after.(self(), :prune, delay)}
  end
end
