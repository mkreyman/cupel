defmodule Cupel.Evals do
  @moduledoc """
  Runs a task over every example of a dataset and scores each output: an experiment.

  An experiment is a named run (`cupel_experiments`, unique per dataset and name) whose
  per-example outcomes are rows (`cupel_results`, unique per experiment and example), each
  written as soon as its example finishes. Running again with the same name resumes: only
  examples with no result yet run, so a run that lost its database or was stopped picks up
  where it left off, and two overlapping runs store each example once.

      {:ok, experiment} =
        Cupel.Evals.run(dataset.id, &MyApp.Assistant.answer/1, [Cupel.Scorers.ExactMatch],
          name: "prompt-v2"
        )

  `mix cupel.eval` runs an eval module declared with `use Cupel.Eval`.

  Each stored result emits `[:cupel, :eval, :example]` with measurements
  `%{duration_us: n}` and metadata `%{name: instance, experiment_id: id, example_id: id,
  status: :ok | :error | :timeout}`, after its row is written.
  """

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Datasets
  alias Cupel.Example
  alias Cupel.Experiment
  alias Cupel.Migration
  alias Cupel.Result
  alias Cupel.Scorer
  alias Cupel.Span
  alias Cupel.Store

  @page_size 500
  @read_timeout 5_000
  @int8_max 9_223_372_036_854_775_807

  @typedoc """
  `:not_started` when no `:config` is given and no instance runs under `Cupel`;
  `:timeout` when a query ran past its timeout; `:unavailable` for any other database or
  connection failure.
  """
  @type error :: {:error, :not_started | :timeout | :unavailable}

  @typedoc "What `summary/2` returns: counts and, per scorer name, `{mean, scored}`."
  @type summary :: %{
          examples: non_neg_integer(),
          done: non_neg_integer(),
          errors: non_neg_integer(),
          timeouts: non_neg_integer(),
          means: %{optional(String.t()) => {float(), pos_integer()}}
        }

  @doc """
  Runs `task_fun` over every example of dataset `dataset_id` that has no result yet in the
  experiment `opts[:name]`, scores each output with `scorers`, and returns
  `{:ok, %Cupel.Experiment{}}` with `finished_at` set and `stats` (`run`, `skipped`,
  `errors`, `timeouts`) describing this run.

  `task_fun` gets the example's input (a map; a copied span's non-map input arrives as
  `%{"value" => v}`, see `Cupel.Example.unwrap/1`) and returns `{:ok, output}` or
  `{:error, reason}`. An error, a raise, an exit, any other return or an output that is
  not JSON-encodable is stored with status `:error` and the reason as text, and the run
  continues. An example whose task and scorers together run past `:timeout` is killed and
  stored with status `:timeout`.

  Options:

    * `:name` (required) - the experiment's name; the same name resumes the experiment
    * `:task_version`, `:metadata` (a JSON-encodable map) - stored on the experiment when
      it is first created
    * `:concurrency` - examples run at once (default the config's `eval_concurrency`, 4)
    * `:timeout` - ms per example (default the config's `eval_timeout_ms`, 60,000)
    * `:config`, `:scopes` - as `Cupel.Datasets`; a dataset outside `:scopes` is
      `{:error, :not_found}`
    * `:page_size` - examples read per query (default 500)
    * `:now` - a 0-arity clock (default `DateTime.utc_now/0`)

  Returns `{:error, {:invalid_option, key}}` for a bad option, `{:error, :not_found}` for
  a missing dataset (nothing is written in either case), and `{:error, :timeout}` or
  `{:error, :unavailable}` when the database fails; a failure while storing results ends
  the run with `finished_at` unset, and the next run resumes it.
  """
  @spec run(term(), (map() -> {:ok, term()} | {:error, term()}), [Scorer.t()], keyword()) ::
          {:ok, Experiment.t()}
          | {:error, {:invalid_option, atom()} | :not_found}
          | error()
  def run(dataset_id, task_fun, scorers, opts \\ []) do
    with {:ok, config} <- config(opts),
         {:ok, run_opts} <- run_options(task_fun, scorers, opts, config),
         {:ok, dataset} <-
           Datasets.get_dataset(dataset_id,
             config: config,
             scopes: Keyword.get(opts, :scopes, :all)
           ) do
      Store.guard(fn -> start(dataset, task_fun, run_opts, opts, config) end)
    end
  end

  defp run_options(task_fun, scorers, opts, config) do
    with :ok <- check(is_function(task_fun, 1), :task),
         {:ok, scorers} <- scorers(scorers),
         {:ok, name} <- name(Keyword.get(opts, :name)),
         {:ok, task_version} <- task_version(Keyword.get(opts, :task_version)),
         {:ok, metadata} <- metadata(Keyword.get(opts, :metadata, %{})) do
      {:ok,
       %{
         scorers: scorers,
         name: name,
         task_version: task_version,
         metadata: metadata,
         concurrency: pos_int(opts[:concurrency], config.eval_concurrency),
         timeout: pos_int(opts[:timeout], config.eval_timeout_ms),
         page_size: pos_int(opts[:page_size], @page_size)
       }}
    end
  end

  defp check(true, _key), do: :ok
  defp check(false, key), do: {:error, {:invalid_option, key}}

  defp scorers(scorers) when is_list(scorers) do
    normalized = Enum.map(scorers, &Scorer.normalize/1)

    with true <- Enum.all?(normalized, &match?({:ok, _}, &1)),
         entries = Enum.map(normalized, fn {:ok, s} -> s end),
         # The scores map is keyed by name, so a second scorer of one name would overwrite
         # the first one's score.
         true <- unique_names?(entries) do
      {:ok, entries}
    else
      false -> {:error, {:invalid_option, :scorers}}
    end
  end

  defp scorers(_), do: {:error, {:invalid_option, :scorers}}

  defp unique_names?(entries) do
    names = Enum.map(entries, &Scorer.name/1)
    length(Enum.uniq(names)) == length(names)
  end

  defp name(name) when is_binary(name) and name != "" do
    if Span.text?(name), do: {:ok, name}, else: {:error, {:invalid_option, :name}}
  end

  defp name(_), do: {:error, {:invalid_option, :name}}

  defp task_version(nil), do: {:ok, nil}
  defp task_version(v) when is_binary(v), do: if(Span.text?(v), do: {:ok, v}, else: tv_error())
  defp task_version(_), do: tv_error()

  defp tv_error, do: {:error, {:invalid_option, :task_version}}

  defp metadata(%{} = m) when not is_struct(m),
    do: if(Span.json?(m), do: {:ok, m}, else: {:error, {:invalid_option, :metadata}})

  defp metadata(_), do: {:error, {:invalid_option, :metadata}}

  defp pos_int(n, _default) when is_integer(n) and n > 0, do: n
  defp pos_int(_, default), do: default

  ## The run

  defp start(dataset, task_fun, run_opts, opts, config) do
    experiment = experiment!(dataset, run_opts, opts, config)
    skipped = count_results(experiment.id, config)
    {:ok, sup} = Task.Supervisor.start_link()

    try do
      stats = stream(experiment, dataset, task_fun, run_opts, sup, config)
      finished = finish!(experiment, opts, config)
      {:ok, %{finished | stats: Map.put(stats, :skipped, skipped)}}
    after
      Supervisor.stop(sup)
    end
  end

  # INSERT ... ON CONFLICT (dataset_id, name) DO NOTHING, then a read, so two starting runs
  # share one row and the first run's started_at, task_version and metadata are kept.
  defp experiment!(dataset, run_opts, opts, config) do
    now = now(opts)

    row = %{
      dataset_id: dataset.id,
      scope: dataset.scope,
      name: run_opts.name,
      task_version: run_opts.task_version,
      metadata: run_opts.metadata,
      started_at: now,
      inserted_at: now,
      updated_at: now
    }

    config.repo.insert_all(
      Experiment,
      [row],
      repo_opts(config) ++ [on_conflict: :nothing, conflict_target: [:dataset_id, :name]]
    )

    query = from(x in Experiment, where: x.dataset_id == ^dataset.id and x.name == ^run_opts.name)
    config.repo.one(query, repo_opts(config))
  end

  defp count_results(experiment_id, config) do
    query = from(r in Result, where: r.experiment_id == ^experiment_id, select: count(r.id))
    config.repo.one(query, repo_opts(config))
  end

  defp finish!(experiment, opts, config) do
    now = now(opts)
    query = from(x in Experiment, where: x.id == ^experiment.id)
    config.repo.update_all(query, [set: [finished_at: now, updated_at: now]], repo_opts(config))
    %{experiment | finished_at: now, updated_at: now}
  end

  defp stream(experiment, dataset, task_fun, run_opts, sup, config) do
    zero = %{run: 0, errors: 0, timeouts: 0}

    examples = pending_examples(experiment.id, dataset.id, run_opts.page_size, config)

    sup
    |> Task.Supervisor.async_stream_nolink(
      examples,
      fn example -> execute(example, task_fun, run_opts) end,
      max_concurrency: run_opts.concurrency,
      timeout: run_opts.timeout,
      on_timeout: :kill_task,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Enum.reduce(zero, fn element, stats ->
      outcome = outcome(element, run_opts.timeout)
      store!(experiment, outcome, config)
      count(stats, outcome.status)
    end)
  end

  defp count(stats, :ok), do: %{stats | run: stats.run + 1}
  defp count(stats, :error), do: %{stats | run: stats.run + 1, errors: stats.errors + 1}
  defp count(stats, :timeout), do: %{stats | run: stats.run + 1, timeouts: stats.timeouts + 1}

  # The examples of the dataset with no result in the experiment, in keyset pages by id,
  # so a large dataset is never loaded at once.
  defp pending_examples(experiment_id, dataset_id, page_size, config) do
    Stream.resource(
      fn -> 0 end,
      fn
        :done ->
          {:halt, :done}

        last_id ->
          experiment_id
          |> pending_page(dataset_id, last_id, page_size)
          |> config.repo.all(repo_opts(config))
          |> next_page(page_size)
      end,
      fn _ -> :ok end
    )
  end

  defp pending_page(experiment_id, dataset_id, last_id, page_size) do
    done =
      from(r in Result,
        where: r.experiment_id == ^experiment_id and r.example_id == parent_as(:example).id,
        select: 1
      )

    from(e in Example,
      as: :example,
      where: e.dataset_id == ^dataset_id and e.id > ^last_id,
      where: not exists(subquery(done)),
      order_by: [asc: e.id],
      limit: ^page_size
    )
  end

  defp next_page([], _page_size), do: {:halt, :done}

  defp next_page(page, page_size) do
    {page, if(length(page) < page_size, do: :done, else: List.last(page).id)}
  end

  # Runs in the task process: the task, then the scorers, so the timeout covers both.
  defp execute(example, task_fun, run_opts) do
    started = System.monotonic_time(:microsecond)
    outcome = attempt(example, task_fun, run_opts.scorers)

    Map.merge(outcome, %{
      example_id: example.id,
      duration_us: System.monotonic_time(:microsecond) - started
    })
  end

  defp attempt(example, task_fun, scorers) do
    case call(fn -> task_fun.(example.input) end) do
      {:ok, {:ok, output}} ->
        scored(example, output, scorers)

      {:ok, {:error, reason}} ->
        failed(inspect(reason))

      {:ok, other} ->
        failed("task returned " <> inspect(other) <> ", not {:ok, _} or {:error, _}")

      {:caught, message} ->
        failed(message)
    end
  end

  defp scored(example, output, scorers) do
    if Span.json?(output) do
      %{
        status: :ok,
        output: %{"value" => output},
        error: nil,
        scores: score_all(example, output, scorers)
      }
    else
      failed("output is not JSON-encodable: " <> inspect(output))
    end
  end

  defp failed(message), do: %{status: :error, output: nil, error: message, scores: %{}}

  # A raise's message, or the inspected reason of an exit or a throw.
  defp call(fun) do
    {:ok, fun.()}
  rescue
    e -> {:caught, Exception.message(e)}
  catch
    :exit, reason -> {:caught, inspect(reason)}
    :throw, value -> {:caught, inspect(value)}
  end

  defp outcome({:ok, outcome}, _timeout), do: outcome

  defp outcome({:exit, {example, :timeout}}, timeout) do
    %{
      example_id: example.id,
      status: :timeout,
      output: nil,
      error: "timed out after #{timeout} ms",
      scores: %{},
      duration_us: timeout * 1_000
    }
  end

  # A task process that died outside the task's own code (killed by a linked process).
  defp outcome({:exit, {example, reason}}, _timeout) do
    %{
      example_id: example.id,
      status: :error,
      output: nil,
      error: inspect(reason),
      scores: %{},
      duration_us: nil
    }
  end

  # ON CONFLICT (experiment_id, example_id) DO NOTHING: an overlapping run that stored the
  # example first keeps its row. The event is emitted only for a row this run wrote.
  defp store!(experiment, outcome, config) do
    row = %{
      experiment_id: experiment.id,
      example_id: outcome.example_id,
      output: outcome.output,
      scores: outcome.scores,
      status: outcome.status,
      error: outcome.error,
      duration_us: outcome.duration_us,
      inserted_at: DateTime.utc_now()
    }

    opts =
      repo_opts(config) ++ [on_conflict: :nothing, conflict_target: [:experiment_id, :example_id]]

    case config.repo.insert_all(Result, [row], opts) do
      {1, _} ->
        :telemetry.execute(
          [:cupel, :eval, :example],
          %{duration_us: outcome.duration_us || 0},
          %{
            name: config.name,
            experiment_id: experiment.id,
            example_id: outcome.example_id,
            status: outcome.status
          }
        )

      {0, _} ->
        :ok
    end
  end

  ## Scoring

  @doc """
  Scores `output` for `example` with each scorer and returns `{:ok, scores}`, the scores
  map stored on a result: each scorer's name (`Cupel.Scorer.name/1`) maps to
  `%{"score" => float, "details" => map}`, a boolean score becoming `1.0` or `0.0`, or to
  `%{"error" => reason}` when the scorer returns `{:error, reason}`, raises, exits or
  answers outside the `Cupel.Scorer` contract.

  Returns `{:error, {:invalid_option, :scorers}}`, as `run/4` does, when an entry is not a
  scorer or two scorers share a name (the second would overwrite the first one's score).
  Never raises.
  """
  @spec score_example(Example.t(), term(), [Scorer.t()]) ::
          {:ok, %{optional(String.t()) => map()}} | {:error, {:invalid_option, :scorers}}
  def score_example(example, output, scorers) do
    with {:ok, entries} <- scorers(scorers), do: {:ok, score_all(example, output, entries)}
  end

  # Entries already normalized and checked by scorers/1.
  defp score_all(example, output, entries) do
    Map.new(entries, fn {module, opts} ->
      {Scorer.name({module, opts}), score_one(module, example, output, opts)}
    end)
  end

  defp score_one(module, example, output, opts) do
    case call(fn -> module.score(example, output, opts) end) do
      {:ok, {:ok, score, details}} -> stored_score(score, details)
      {:ok, {:error, reason}} -> %{"error" => inspect(reason)}
      {:ok, other} -> %{"error" => "scorer returned " <> inspect(other)}
      {:caught, message} -> %{"error" => message}
    end
  end

  defp stored_score(score, details) when is_map(details) and not is_struct(details) do
    cond do
      not Span.json?(details) -> %{"error" => "scorer details are not JSON-encodable"}
      is_boolean(score) -> %{"score" => if(score, do: 1.0, else: 0.0), "details" => details}
      is_number(score) -> %{"score" => score / 1, "details" => details}
      true -> %{"error" => "scorer returned a score that is not a number: " <> inspect(score)}
    end
  end

  defp stored_score(_score, details),
    do: %{"error" => "scorer details are not a map: " <> inspect(details)}

  ## Summary

  @doc """
  Counts an experiment's examples (those of its dataset), stored results, errors and
  timeouts, and per scorer name the mean score over its ok results that hold one, as
  `{mean, scored}`, in one query. Returns `{:error, :not_found}` when the experiment does
  not exist or its scope is outside `opts[:scopes]`. Options: `:config`, `:scopes`,
  `:timeout`.
  """
  @spec summary(term(), keyword()) :: {:ok, summary()} | {:error, :not_found} | error()
  def summary(experiment_id, opts \\ []) do
    with :ok <- valid_id(experiment_id),
         {:ok, scopes} <- scopes(opts),
         {:ok, config} <- config(opts) do
      Store.guard(fn -> summary_query(experiment_id, scopes, opts, config) end)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  defp summary_query(experiment_id, scopes, opts, config) do
    p = Migration.quote_ident(config.prefix)

    sql = """
    WITH x AS (
      SELECT id, dataset_id FROM #{p}.cupel_experiments
      WHERE id = $1 AND ($2::text[] IS NULL OR scope = ANY($2::text[]))
    ), r AS (
      SELECT status, scores FROM #{p}.cupel_results WHERE experiment_id = (SELECT id FROM x)
    )
    SELECT
      (SELECT count(*) FROM x),
      (SELECT count(*) FROM #{p}.cupel_examples e WHERE e.dataset_id = (SELECT dataset_id FROM x)),
      (SELECT count(*) FROM r),
      (SELECT count(*) FROM r WHERE status = 'error'),
      (SELECT count(*) FROM r WHERE status = 'timeout'),
      (SELECT coalesce(jsonb_object_agg(m.key, jsonb_build_array(m.mean, m.n)), '{}'::jsonb)
       FROM (
         SELECT s.key, avg((s.value->>'score')::float8) AS mean, count(*) AS n
         FROM r, jsonb_each(r.scores) AS s
         WHERE r.status = 'ok' AND jsonb_typeof(s.value->'score') = 'number'
         GROUP BY s.key
       ) m)
    """

    timeout = Keyword.get(opts, :timeout, @read_timeout)
    params = [experiment_id, if(scopes == :all, do: nil, else: scopes)]

    case config.repo.query(sql, params, timeout: timeout) do
      # Store.guard maps the exception to :timeout or :unavailable.
      {:error, exception} ->
        raise exception

      {:ok, %{rows: [[0 | _]]}} ->
        {:error, :not_found}

      {:ok, %{rows: [[1, examples, done, errors, timeouts, means]]}} ->
        {:ok,
         %{
           examples: examples,
           done: done,
           errors: errors,
           timeouts: timeouts,
           means: Map.new(means, fn {name, [mean, n]} -> {name, {mean / 1, n}} end)
         }}
    end
  end

  ## Options

  defp config(opts) do
    case Keyword.get(opts, :config) do
      %Config{} = config ->
        {:ok, config}

      _ ->
        case Config.fetch(Cupel) do
          {:ok, config} -> {:ok, config}
          :error -> {:error, :not_started}
        end
    end
  end

  # As Cupel.Store: :all, a list of strings (entries Postgres would refuse dropped), and
  # anything else sees nothing.
  defp scopes(opts) do
    case Keyword.get(opts, :scopes, :all) do
      :all ->
        {:ok, :all}

      scopes when is_list(scopes) ->
        if Enum.all?(scopes, &is_binary/1),
          do: non_empty(Enum.filter(scopes, &Span.text?/1)),
          else: :none

      _ ->
        :none
    end
  end

  defp non_empty([]), do: :none
  defp non_empty(scopes), do: {:ok, scopes}

  defp valid_id(id) when is_integer(id) and id > 0 and id <= @int8_max, do: :ok
  defp valid_id(_), do: :none

  defp now(opts) do
    case Keyword.get(opts, :now) do
      fun when is_function(fun, 0) -> fun.()
      _ -> DateTime.utc_now()
    end
  end

  # The runner's own writes and reads use the instance's prefix. The insert timeout is
  # the writer's: an eval run is not interactive.
  defp repo_opts(config), do: [prefix: config.prefix, timeout: 15_000]
end
