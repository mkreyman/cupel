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

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Dataset
  alias Cupel.Datasets
  alias Cupel.ErrorText
  alias Cupel.Example
  alias Cupel.Experiment
  alias Cupel.Migration
  alias Cupel.Redactor
  alias Cupel.Redactor.Pipeline
  alias Cupel.Result
  alias Cupel.Scorer
  alias Cupel.Span
  alias Cupel.Store

  @page_size 500

  # How long one claim query may take on the run's claims connection.
  @claim_timeout 15_000
  @read_timeout 5_000
  @stopped_after 300_000
  @list_page_size 50
  @max_page_size 200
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
          means: %{optional(String.t()) => {float(), pos_integer()}},
          finished_at: DateTime.t() | nil,
          stalled: boolean()
        }

  @doc """
  Runs `task_fun` over every example of dataset `dataset_id` that has no result yet in the
  experiment `opts[:name]`, scores each output with `scorers`, and returns
  `{:ok, %Cupel.Experiment{}}` with `stats` (`run`, `skipped`, `errors`, `timeouts`)
  describing this run and `finished_at` set when every example of the dataset has a
  result. A run that ends while an example still has none (an overlapping run is still
  filling it, or it was added after this run read its pages) leaves `finished_at` nil,
  and the run that stores the last missing result sets it.

  Each example is claimed (a Postgres advisory lock on one connection the run opens with
  the repo's settings, outside its pool) before it runs, so two runs of one experiment at
  once split the pending examples and none runs twice. The claims end with the run, also
  when it crashes; a run that cannot take a claim ends with `{:error, :unavailable}`.
  The claim is a session advisory lock, so the claims connection must reach PostgreSQL
  itself: when the repo points at PgBouncer in transaction mode, each claim and its
  release can land on different server sessions and claims silently stop excluding one
  another. Give such a host's eval runs a repo configured with a direct URL.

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
    * `:now` - a 0-arity clock for the experiment's `started_at` and `finished_at` and
      its results' `inserted_at` (default the instance's `:now`)

  Resuming a finished experiment that still has examples without a result clears its
  `finished_at` when the run starts, so it reads as running, and sets it again at the end.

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
         page_size: pos_int(opts[:page_size], @page_size),
         # Whose code may write a failure's text (Cupel.ErrorText, hardening #12 review 1).
         host_app: ErrorText.host_app(config)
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
    # One clock for the whole run: the run's :now when given, else the instance's, so the
    # experiment's times and its results' inserted_at (read by the stalled check) agree.
    config = run_clock(config, opts)
    experiment = experiment!(dataset, run_opts, opts, config)
    skipped = stored_count(experiment.id, config)
    experiment = reopen!(experiment, dataset, opts, config)
    {:ok, sup} = Task.Supervisor.start_link()

    try do
      claims = start_claims(sup, config)
      stats = stream(experiment, dataset, task_fun, run_opts, {sup, claims}, config)
      finished = finish!(experiment, dataset, opts, config)
      {:ok, %{finished | stats: Map.put(stats, :skipped, skipped)}}
    after
      Supervisor.stop(sup)
    end
  end

  # INSERT ... ON CONFLICT (dataset_id, name) DO NOTHING, then a read, so two starting runs
  # share one row and the first run's started_at, task_version and metadata are kept.
  defp experiment!(dataset, run_opts, _opts, config) do
    now = config.now.()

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

  defp stored_count(experiment_id, config) do
    query = from(r in Result, where: r.experiment_id == ^experiment_id, select: count(r.id))
    config.repo.one(query, repo_opts(config))
  end

  # A finished experiment resumed with examples still missing is running again: clear
  # finished_at so a screen reads Running (not Finished) until finish!/4 sets it at the
  # end. With nothing missing it stays finished, so a rerun that stores nothing never
  # flips it.
  defp reopen!(%Experiment{finished_at: nil} = experiment, _dataset, _opts, _config),
    do: experiment

  defp reopen!(experiment, dataset, _opts, config) do
    pending = pending_page(experiment.id, dataset.id, 0, 1)

    if config.repo.exists?(pending, repo_opts(config)) do
      now = config.now.()
      query = from(x in Experiment, where: x.id == ^experiment.id)
      config.repo.update_all(query, [set: [finished_at: nil, updated_at: now]], repo_opts(config))
      %{experiment | finished_at: nil, updated_at: now}
    else
      experiment
    end
  end

  # Sets finished_at only when no example of the dataset is still missing a result, in one
  # UPDATE ... WHERE NOT EXISTS, so a run that ends while an overlapping run is still
  # filling results leaves the experiment unfinished and the last run to end sets it.
  defp finish!(experiment, dataset, _opts, config) do
    now = config.now.()
    pending = pending_page(experiment.id, dataset.id, 0, 1)

    query =
      from(x in Experiment, where: x.id == ^experiment.id and not exists(subquery(pending)))

    case config.repo.update_all(
           query,
           [set: [finished_at: now, updated_at: now]],
           repo_opts(config)
         ) do
      {1, _} -> %{experiment | finished_at: now, updated_at: now}
      {0, _} -> %{experiment | finished_at: nil}
    end
  end

  defp stream(experiment, dataset, task_fun, run_opts, {sup, claims}, config) do
    zero = %{run: 0, errors: 0, timeouts: 0}

    examples =
      experiment.id
      |> pending_examples(dataset.id, run_opts.page_size, config)
      |> Stream.filter(&claim(claims, experiment.id, &1.id, config))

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
      # The status stored, which a failed redaction turns into :error.
      status = store!(experiment, outcome, config)
      release(claims, experiment.id, outcome.example_id, config)
      count(stats, status)
    end)
  end

  ## Claims (hardening #11 item 33)
  #
  # Two runs of one experiment at once each read the same pending examples, so without a
  # claim each task and judge call was paid twice. Before an example runs, the run takes
  # a session advisory lock on (experiment, example) with pg_try_advisory_lock; an example
  # another run holds, or one stored since this run read its page, is left alone. The lock
  # is released once the result is stored.
  #
  # The locks live on a connection of their own, opened by one process per run under the
  # run's task supervisor, not on the repo's pool: a pooled connection goes back to the
  # pool between queries (a session lock would stay behind on it), and a long checkout
  # would give the run's own queries no timeout and, under a host's Ecto sandbox, block
  # every other query of the test. The claims therefore end with the run: on return,
  # raise or crash the supervisor stops that process, its connection closes and Postgres
  # drops every lock it held. A lost connection is not reopened (backoff_type: :stop), so
  # the next claim fails and the run ends as a database failure that the next run
  # resumes, never running unclaimed. A slow claim fails after @claim_timeout. Locks held
  # by a crashed node's connection last until Postgres notices the socket is gone; until
  # then those examples are skipped, the experiment stays unfinished, and a later run
  # fills them.
  defp start_claims(sup, config) do
    {:ok, pid} = Task.Supervisor.start_child(sup, fn -> hold_claims(config) end)
    pid
  end

  defp hold_claims(config) do
    # Trapped, so the supervisor's shutdown and the connection's end are messages: this
    # process returns normally and its linked connection closes with it.
    Process.flag(:trap_exit, true)

    case connect_claims(config.repo) do
      {:ok, conn} -> serve_claims(conn)
      _ -> :ok
    end
  end

  # A repo whose config/0 is missing or raises leaves the run without claims: the first
  # claim finds no process and ends the run as unavailable.
  defp connect_claims(repo) do
    Postgrex.start_link(claims_options(repo))
  rescue
    _ -> :error
  end

  defp serve_claims(conn) do
    receive do
      {:"$gen_call", from, {:query, sql, params}} ->
        GenServer.reply(from, claims_query(conn, sql, params))
        serve_claims(conn)

      {:EXIT, _pid, _reason} ->
        :ok
    end
  end

  defp claims_query(conn, sql, params) do
    Postgrex.query(conn, sql, params, timeout: @claim_timeout)
  catch
    :exit, reason -> {:error, reason}
  end

  # The host repo's connection settings, as one connection outside its pool.
  defp claims_options(repo) do
    repo.config()
    |> Keyword.drop([:name, :pool, :pool_size, :pool_count, :log, :telemetry_prefix])
    |> Keyword.merge(pool_size: 1, backoff_type: :stop)
  end

  defp claim(claims, experiment_id, example_id, config) do
    case claims_call(claims, "pg_try_advisory_lock", claim_key(config, experiment_id, example_id)) do
      {:ok, %{rows: [[true]]}} ->
        if stored?(experiment_id, example_id, config) do
          release(claims, experiment_id, example_id, config)
          false
        else
          true
        end

      {:ok, %{rows: [[false]]}} ->
        false

      other ->
        # Ends the run; Store.guard/1 returns it as {:error, :unavailable}.
        exit({:cupel_claim, other})
    end
  end

  # Best effort: a lock this misses ends with the claims connection at the end of the run.
  defp release(claims, experiment_id, example_id, config) do
    claims_call(claims, "pg_advisory_unlock", claim_key(config, experiment_id, example_id))
    :ok
  catch
    :exit, _ -> :ok
  end

  defp claims_call(claims, function, {class, key}) do
    GenServer.call(
      claims,
      {:query, "SELECT #{function}($1::int4, $2::int4)", [class, key]},
      @claim_timeout + 1_000
    )
  end

  # The two-int4 lock key: the class names Cupel's claims in the instance's prefix (two
  # prefixes in one database never share one), the key hashes (experiment, example). Two
  # examples whose hashes collide only make one of them wait for a later run.
  defp claim_key(config, experiment_id, example_id) do
    {:erlang.phash2({:cupel_eval_claim, config.prefix}),
     :erlang.phash2({experiment_id, example_id}, 4_294_967_296) - 2_147_483_648}
  end

  defp stored?(experiment_id, example_id, config) do
    query =
      from(r in Result, where: r.experiment_id == ^experiment_id and r.example_id == ^example_id)

    config.repo.exists?(query, repo_opts(config))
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
    outcome = attempt(example, task_fun, run_opts.scorers, run_opts.host_app)

    Map.merge(outcome, %{
      example_id: example.id,
      duration_us: System.monotonic_time(:microsecond) - started
    })
  end

  defp attempt(example, task_fun, scorers, host_app) do
    case call(fn -> task_fun.(example.input) end, host_app) do
      {:ok, {:ok, output}} ->
        scored(example, output, scorers, host_app)

      {:ok, {:error, reason}} ->
        failed(ErrorText.reason(reason))

      {:ok, other} ->
        failed("task returned " <> ErrorText.shape(other) <> ", not {:ok, _} or {:error, _}")

      {:caught, message} ->
        failed(message)
    end
  end

  defp scored(example, output, scorers, host_app) do
    if Span.json?(output) do
      %{
        status: :ok,
        output: %{"value" => output},
        error: nil,
        scores: score_all(example, output, scorers, host_app)
      }
    else
      failed("output is not JSON-encodable: " <> ErrorText.shape(output))
    end
  end

  defp failed(message), do: %{status: :error, output: nil, error: safe(message), scores: %{}}

  # Postgres text and jsonb refuse a NUL byte and invalid UTF-8 (and Postgrex's Jason
  # encoding raises on the latter), so every message built from a task's or a scorer's term
  # passes through here before it is stored: each offending byte becomes U+FFFD.
  defp safe(text) do
    if Span.text?(text),
      do: text,
      else: text |> String.replace_invalid() |> String.replace(<<0>>, "�")
  end

  # The shape of a task's or scorer's term for error text, never its values (#11 item 2).
  defp shape(term), do: ErrorText.shape(term)

  # A raise's message, or the shape of an exit reason or a thrown value (Cupel.ErrorText:
  # never the values the task or scorer handled).
  # The raw :error reason, not a rescued exception: a rescue turns an Erlang `{:badarg, term}`
  # into an ArgumentError whose message quotes the term (hardening #12 review 1).
  defp call(fun, host_app) do
    {:ok, fun.()}
  catch
    :error, reason -> {:caught, ErrorText.message(:error, reason, __STACKTRACE__, host_app)}
    :exit, reason -> {:caught, ErrorText.message(:exit, reason, [])}
    :throw, value -> {:caught, ErrorText.message(:throw, value, [])}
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
      error: safe(ErrorText.message(:exit, reason, [])),
      scores: %{},
      duration_us: nil
    }
  end

  # ON CONFLICT (experiment_id, example_id) DO NOTHING: an overlapping run that stored the
  # example first keeps its row. The event is emitted only for a row this run wrote.
  # Returns the status stored.
  defp store!(experiment, outcome, config) do
    outcome = redact_outcome(outcome, config)

    row = %{
      experiment_id: experiment.id,
      example_id: outcome.example_id,
      output: outcome.output,
      scores: outcome.scores,
      status: outcome.status,
      error: outcome.error,
      duration_us: outcome.duration_us,
      inserted_at: config.now.()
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

    outcome.status
  end

  # Gap analysis G3: a result's output, error and every scorer's details and error are host
  # content, so the instance's redactors run over them (as a span's :output, :error and
  # :attributes %{"scores" => scores}), then each is bounded by max_field_bytes, as a span's
  # fields are. A failed redaction stores the result as an error that names the redactor
  # (code, not content) and holds no output or scores.
  defp redact_outcome(outcome, config) do
    span =
      Pipeline.content_span(%{
        name: "cupel.result",
        output: outcome.output,
        error: outcome.error,
        attributes: %{"scores" => outcome.scores}
      })

    with {:ok, redacted} <- Redactor.run(span, config.redactors),
         %{attributes: %{"scores" => scores}} when is_map(scores) <- redacted do
      max = config.max_field_bytes

      %{
        outcome
        | output: bound_value(redacted.output, max),
          error: bound_text(redacted.error, max),
          scores: Map.new(scores, fn {name, score} -> {name, bound_score(score, max)} end)
      }
    else
      failure ->
        %{
          outcome
          | status: :error,
            output: nil,
            scores: %{},
            error: "Cupel could not redact this result (#{redactor_name(failure)})."
        }
    end
  end

  defp redactor_name({:error, {module, _reason}}), do: inspect(module)
  defp redactor_name(_redacted), do: "a redactor removed its scores"

  defp bound_value(nil, _max), do: nil
  defp bound_value(value, max), do: Pipeline.value(value, max)

  defp bound_text(text, max) when is_binary(text), do: Pipeline.text(text, max)
  defp bound_text(other, _max), do: other

  defp bound_score(%{"details" => details} = score, max),
    do: %{score | "details" => Pipeline.value(details, max)}

  defp bound_score(%{"error" => error} = score, max) when is_binary(error),
    do: %{score | "error" => Pipeline.text(error, max)}

  defp bound_score(score, _max), do: score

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
    with {:ok, entries} <- scorers(scorers), do: {:ok, score_all(example, output, entries, nil)}
  end

  # Entries already normalized and checked by scorers/1.
  defp score_all(example, output, entries, host_app) do
    Map.new(entries, fn {module, opts} ->
      {Scorer.name({module, opts}), score_one(module, example, output, opts, host_app)}
    end)
  end

  defp score_one(module, example, output, opts, host_app) do
    case call(fn -> module.score(example, output, opts) end, host_app) do
      {:ok, {:ok, score, details}} -> stored_score(score, details)
      {:ok, {:error, reason}} -> score_error(ErrorText.reason(reason))
      {:ok, other} -> score_error("scorer returned " <> ErrorText.shape(other))
      {:caught, message} -> score_error(message)
    end
  end

  defp stored_score(score, details) when is_map(details) and not is_struct(details) do
    cond do
      not Span.json?(details) -> score_error("scorer details are not JSON-encodable")
      is_boolean(score) -> %{"score" => if(score, do: 1.0, else: 0.0), "details" => details}
      is_number(score) -> float_score(score, details)
      true -> score_error("scorer returned a score that is not a number: " <> shape(score))
    end
  end

  defp stored_score(_score, details),
    do: score_error("scorer details are not a map: " <> shape(details))

  # An integer past the float range (10 ** 400) cannot become a float.
  defp float_score(score, details) do
    %{"score" => score / 1, "details" => details}
  rescue
    ArithmeticError -> score_error("scorer returned a score outside the float range")
  end

  defp score_error(message), do: %{"error" => safe(message)}

  ## Summary

  @doc """
  Counts an experiment's examples (those of its dataset), stored results, errors and
  timeouts, and per scorer name the mean score over its ok results that hold one, as
  `{mean, scored}`, in one query. It also returns the experiment's `finished_at` and
  `stalled`: true when no result was stored within `:stopped_after` ms (default 300,000)
  of the database's clock, the start counting as the first activity, so a screen tells a
  running experiment from one whose process went away without reading an application
  clock. Returns `{:error, :not_found}` when the experiment does not exist or its scope
  is outside `opts[:scopes]`. Options: `:config`, `:scopes`, `:timeout`, `:stopped_after`.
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

    # The timestamps are timestamptz, so they compare with now() directly: no application
    # clock is read, and the session's TimeZone cannot shift the comparison (a naive
    # `now() AT TIME ZONE 'UTC'` would be read back in the session's zone).
    sql = """
    WITH x AS (
      SELECT id, dataset_id, started_at, finished_at FROM #{p}.cupel_experiments
      WHERE id = $1 AND ($2::text[] IS NULL OR scope = ANY($2::text[]))
    ), r AS (
      SELECT status, scores, inserted_at FROM #{p}.cupel_results
      WHERE experiment_id = (SELECT id FROM x)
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
       ) m),
      (SELECT finished_at FROM x),
      coalesce((SELECT max(inserted_at) FROM r), (SELECT started_at FROM x))
        < now() - make_interval(secs => $3::float8)
    """

    timeout = Keyword.get(opts, :timeout, @read_timeout)
    params = [experiment_id, if(scopes == :all, do: nil, else: scopes), stopped_after(opts)]

    case config.repo.query(sql, params, timeout: timeout) do
      # Store.guard maps the exception to :timeout or :unavailable.
      {:error, exception} ->
        raise exception

      {:ok, %{rows: [[0 | _]]}} ->
        {:error, :not_found}

      {:ok, %{rows: [[1, examples, done, errors, timeouts, means, finished_at, stalled]]}} ->
        {:ok,
         %{
           examples: examples,
           done: done,
           errors: errors,
           timeouts: timeouts,
           means: Map.new(means, fn {name, [mean, n]} -> {name, {mean / 1, n}} end),
           finished_at: utc(finished_at),
           stalled: stalled == true
         }}
    end
  end

  # Postgrex decodes a timestamptz as a DateTime in UTC.
  defp utc(nil), do: nil
  defp utc(%DateTime{} = at), do: at

  # The stopped threshold in seconds, from :stopped_after in ms.
  defp stopped_after(opts) do
    case Keyword.get(opts, :stopped_after) do
      ms when is_integer(ms) and ms >= 0 -> ms / 1000
      _ -> @stopped_after / 1000
    end
  end

  ## Reading experiments and results (the dashboard's and the MCP tools' reads)

  @doc """
  Lists experiments newest first (`started_at`, then `id`, descending), each with its
  `dataset_name`, `result_count` and `stalled` (true when no result was stored within
  `:stopped_after` ms, default 300,000, of the database's clock; the start counts as the
  first activity). Options: `:config`, `:scopes` (filtering on the experiment's scope),
  `:timeout`, `:limit` (default 50, at most 200), `:offset`, `:stopped_after` and the
  filter `:dataset_id`, which narrows what `:scopes` allows and never widens it.
  """
  @spec list_experiments(keyword()) :: {:ok, [Experiment.t()]} | error()
  def list_experiments(opts \\ []) do
    with {:ok, query} <- experiments_query(opts),
         {:ok, config} <- config(opts) do
      query =
        from(x in query,
          order_by: [desc: x.started_at, desc: x.id],
          limit: ^limit(opts),
          offset: ^offset(opts)
        )

      Store.guard(fn ->
        {:ok, config.repo.all(with_activity(query, opts), read_opts(opts, config))}
      end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  @doc "Counts the experiments `list_experiments/1` matches, ignoring `:limit` and `:offset`."
  @spec count_experiments(keyword()) :: {:ok, non_neg_integer()} | error()
  def count_experiments(opts \\ []) do
    with {:ok, query} <- experiments_query(opts),
         {:ok, config} <- config(opts) do
      query = select(query, [x], count(x.id))
      Store.guard(fn -> {:ok, config.repo.one(query, read_opts(opts, config))} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Returns the experiment with `id`, filled as `list_experiments/1` fills it, or
  `{:error, :not_found}` when there is none or its scope is outside `opts[:scopes]`.
  """
  @spec get_experiment(term(), keyword()) ::
          {:ok, Experiment.t()} | {:error, :not_found} | error()
  def get_experiment(id, opts \\ []) do
    with :ok <- valid_id(id),
         {:ok, query} <- visible_experiments(opts),
         {:ok, config} <- config(opts) do
      query = query |> where([x], x.id == ^id) |> with_activity(opts)

      Store.guard(fn -> query |> config.repo.one(read_opts(opts, config)) |> found() end)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Lists the results of experiment `experiment_id` by example id, each with its `example`,
  or `{:ok, []}` when the experiment does not exist or its scope is outside
  `opts[:scopes]`. Options: `:config`, `:scopes`, `:timeout`, `:limit` (default 50, at
  most 200), `:offset`.
  """
  @spec list_results(term(), keyword()) :: {:ok, [Result.t()]} | error()
  def list_results(experiment_id, opts \\ []) do
    with :ok <- valid_id(experiment_id),
         {:ok, query} <- results_query(experiment_id, opts),
         {:ok, config} <- config(opts) do
      query =
        from([r, e] in query,
          order_by: [asc: r.example_id],
          limit: ^limit(opts),
          offset: ^offset(opts),
          select: %{r | example: e}
        )

      Store.guard(fn -> {:ok, config.repo.all(query, read_opts(opts, config))} end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  @doc "Counts the results `list_results/2` returns, ignoring `:limit` and `:offset`."
  @spec count_results(term(), keyword()) :: {:ok, non_neg_integer()} | error()
  def count_results(experiment_id, opts \\ []) do
    with :ok <- valid_id(experiment_id),
         {:ok, query} <- results_query(experiment_id, opts),
         {:ok, config} <- config(opts) do
      query = select(query, [r], count(r.id))
      Store.guard(fn -> {:ok, config.repo.one(query, read_opts(opts, config))} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  @typedoc """
  One row of `compare/3`: an example of the shared dataset and each experiment's result
  for it, `nil` where that experiment has none.
  """
  @type compare_row :: %{example: Example.t(), a: Result.t() | nil, b: Result.t() | nil}

  @doc """
  Puts experiments `a_id` and `b_id` side by side: one row per example of their shared
  dataset, by example id, paged by `:limit` (default 50, at most 200) and `:offset`, or by
  keyset with `:after` (only the examples whose id is greater). With `content: false` the
  rows carry no content: each example holds only its `id` and `dataset_id`, and each
  result only its `id`, `experiment_id`, `example_id`, `status`, `scores` and `error` (no
  `output`).

  Returns `{:error, :not_found}` when either experiment does not exist or its scope is
  outside `opts[:scopes]`, and `{:error, :different_datasets}` when they ran on different
  datasets. Options: `:config`, `:scopes`, `:timeout`, `:limit`, `:offset`, `:after`,
  `:content` (default true).
  """
  @spec compare(term(), term(), keyword()) ::
          {:ok, [compare_row()]} | {:error, :not_found | :different_datasets} | error()
  def compare(a_id, b_id, opts \\ []) do
    case compare_pager(a_id, b_id, opts) do
      {:ok, page} -> page.(opts)
      error -> error
    end
  end

  @doc false
  # Checks the pair once and returns a function reading one compare/3 page per call, given
  # the page options (:limit, :offset, :after, :content, :timeout), so a caller paging
  # through a dataset does not re-read the experiments for every page.
  @spec compare_pager(term(), term(), keyword()) ::
          {:ok, (keyword() -> {:ok, [compare_row()]} | error())}
          | {:error, :not_found | :different_datasets}
          | error()
  def compare_pager(a_id, b_id, opts \\ []) do
    with :ok <- valid_id(a_id),
         :ok <- valid_id(b_id),
         {:ok, experiments} <- visible_experiments(opts),
         {:ok, config} <- config(opts),
         {:ok, dataset_id} <-
           Store.guard(fn -> shared_dataset(a_id, b_id, experiments, opts, config) end) do
      {:ok,
       fn page_opts ->
         Store.guard(fn -> compare_page(a_id, b_id, dataset_id, page_opts, config) end)
       end}
    else
      :none -> {:error, :not_found}
      error -> error
    end
  end

  defp shared_dataset(a_id, b_id, experiments, opts, config) do
    pair =
      from(x in experiments, where: x.id in ^[a_id, b_id], select: {x.id, x.dataset_id})

    found = Map.new(config.repo.all(pair, read_opts(opts, config)))

    case {Map.fetch(found, a_id), Map.fetch(found, b_id)} do
      {{:ok, dataset_id}, {:ok, dataset_id}} -> {:ok, dataset_id}
      {{:ok, _}, {:ok, _}} -> {:error, :different_datasets}
      _ -> {:error, :not_found}
    end
  end

  defp compare_page(a_id, b_id, dataset_id, opts, config) do
    query =
      from(e in Example,
        left_join: ra in Result,
        on: ra.example_id == e.id and ra.experiment_id == ^a_id,
        left_join: rb in Result,
        on: rb.example_id == e.id and rb.experiment_id == ^b_id,
        where: e.dataset_id == ^dataset_id,
        order_by: [asc: e.id],
        limit: ^limit(opts),
        offset: ^offset(opts)
      )

    query = query |> compare_after(Keyword.get(opts, :after)) |> compare_select(opts)
    {:ok, config.repo.all(query, read_opts(opts, config))}
  end

  defp compare_after(query, id) when is_integer(id) and id >= 0,
    do: where(query, [e], e.id > ^id)

  defp compare_after(query, _id), do: query

  @compare_example [:id, :dataset_id]
  @compare_result [:id, :experiment_id, :example_id, :status, :scores, :error]

  defp compare_select(query, opts) do
    if Keyword.get(opts, :content, true) == false do
      select(query, [e, ra, rb], %{
        example: struct(e, @compare_example),
        a: struct(ra, @compare_result),
        b: struct(rb, @compare_result)
      })
    else
      select(query, [e, ra, rb], %{example: e, a: ra, b: rb})
    end
  end

  # The experiments the caller may see, or :none when that is none at all.
  defp visible_experiments(opts) do
    query = from(x in Experiment, as: :experiment)

    case scopes(opts) do
      {:ok, :all} -> {:ok, query}
      {:ok, scopes} -> {:ok, where(query, [x], x.scope in ^scopes)}
      :none -> :none
    end
  end

  defp found(nil), do: {:error, :not_found}
  defp found(row), do: {:ok, row}

  defp experiments_query(opts) do
    with {:ok, query} <- visible_experiments(opts) do
      dataset_filter(query, Keyword.fetch(opts, :dataset_id))
    end
  end

  # The :dataset_id filter narrows what :scopes allows; an id that is not one sees nothing.
  defp dataset_filter(query, :error), do: {:ok, query}

  defp dataset_filter(query, {:ok, id}) do
    with :ok <- valid_id(id), do: {:ok, where(query, [x], x.dataset_id == ^id)}
  end

  # The dataset name, the result count and the stalled flag, from one lateral aggregate
  # over the experiment's results (the unique (experiment_id, example_id) index). The
  # columns are timestamptz, compared with now() as summary/2 does.
  defp with_activity(query, opts) do
    activity =
      from(r in Result,
        where: r.experiment_id == parent_as(:experiment).id,
        select: %{n: count(r.id), last: max(r.inserted_at)}
      )

    from(x in query,
      join: d in Dataset,
      on: d.id == x.dataset_id,
      left_lateral_join: a in subquery(activity),
      on: true,
      select: %{
        x
        | dataset_name: d.name,
          result_count: a.n,
          stalled:
            fragment(
              "coalesce(?, ?) < now() - make_interval(secs => ?::float8)",
              a.last,
              x.started_at,
              ^stopped_after(opts)
            )
      }
    )
  end

  # The results of a visible experiment, joined to their examples.
  defp results_query(experiment_id, opts) do
    with {:ok, experiments} <- visible_experiments(opts) do
      ids = select(experiments, [x], x.id)

      {:ok,
       from(r in Result,
         join: e in Example,
         on: e.id == r.example_id,
         where: r.experiment_id == ^experiment_id and r.experiment_id in subquery(ids)
       )}
    end
  end

  defp limit(opts) do
    case Keyword.get(opts, :limit) do
      n when is_integer(n) and n > 0 -> min(n, @max_page_size)
      _ -> @list_page_size
    end
  end

  defp offset(opts) do
    case Keyword.get(opts, :offset) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  # The reads use the instance's prefix and the caller's :timeout (default 5,000 ms).
  defp read_opts(opts, config) do
    timeout =
      case Keyword.get(opts, :timeout) do
        n when is_integer(n) and n > 0 -> n
        _ -> @read_timeout
      end

    [prefix: config.prefix, timeout: timeout]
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

  defp run_clock(config, opts) do
    case Keyword.get(opts, :now) do
      fun when is_function(fun, 0) -> %{config | now: fun}
      _ -> config
    end
  end

  # The runner's own writes and reads use the instance's prefix. The insert timeout is
  # the writer's: an eval run is not interactive.
  defp repo_opts(config), do: [prefix: config.prefix, timeout: 15_000]
end
