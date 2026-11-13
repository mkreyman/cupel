defmodule Cupel.Evals.CLI do
  @moduledoc false

  # The body of `mix cupel.eval`: parses argv, resolves the Cupel instance, checks the eval
  # module, its scorers and its dataset before any experiment is created, runs it and
  # prints the summary. Returns the exit code: 0, 1 for a refusal or a database failure,
  # 2 when the run finished but --fail-on-error or a --min-score was not met, an unfinished
  # experiment meeting neither (hardening #11 item 32, #12 review 11: without them a broken
  # eval still exits 0). The shell is injected (Mix.shell()
  # from the task, a test module in tests).

  alias Cupel.Config
  alias Cupel.Datasets
  alias Cupel.Eval
  alias Cupel.Evals
  alias Cupel.Scorer

  @usage "Usage: mix cupel.eval MyApp.SomeEval [--name NAME] [--concurrency N] [--timeout MS] " <>
           "[--instance NAME] [--fail-on-error] [--min-score SCORER=X]..."
  @switches [
    name: :string,
    concurrency: :integer,
    timeout: :integer,
    instance: :string,
    fail_on_error: :boolean,
    min_score: :keep
  ]

  @doc """
  Runs the eval named in `argv`. Options: `:shell` (required) and `:config`, used when
  argv has no `--instance`; without either the instance named `Cupel` runs it.
  Returns 0, 1 (a refusal or a database failure) or 2 (`--fail-on-error` or a
  `--min-score` not met).
  """
  @spec run([String.t()], keyword()) :: 0 | 1 | 2
  def run(argv, opts) do
    shell = Keyword.fetch!(opts, :shell)

    with {:ok, module_arg, switches} <- parse(argv),
         {:ok, config} <- instance(switches, opts),
         {:ok, module} <- eval_module(module_arg),
         {:ok, scorers} <- eval_scorers(module),
         :ok <- known_scorers(switches, scorers, module),
         {:ok, dataset} <- dataset(module, config) do
      run_eval(module, dataset, scorers, switches, config, shell)
    else
      {:refuse, message} ->
        shell.error(message)
        1
    end
  end

  # --instance names the instance; else the caller's :config; else the one named Cupel.
  defp instance(switches, opts) do
    case {Keyword.fetch(switches, :instance), Keyword.fetch(opts, :config)} do
      {{:ok, arg}, _} -> named_instance(arg)
      {:error, {:ok, %Config{} = config}} -> {:ok, config}
      {:error, _} -> fetch(Cupel, {:refuse, not_started(nil)})
    end
  end

  # An instance name is an atom that already exists: an alias (MyApp.Cupel) or a plain
  # atom (my_cupel). An argument naming no existing atom never creates one.
  defp named_instance(arg) do
    candidates =
      if arg =~ ~r/^[A-Z]/,
        do: ["Elixir." <> String.trim_leading(arg, "Elixir."), arg],
        else: [arg]

    refusal = {:refuse, not_started(arg)}

    Enum.reduce_while(candidates, refusal, fn candidate, acc ->
      case existing_atom(candidate) do
        nil -> {:cont, acc}
        name -> name |> fetch(acc) |> halt_on_ok()
      end
    end)
  end

  defp fetch(name, refusal) do
    case Config.fetch(name) do
      {:ok, config} -> {:ok, config}
      :error -> refusal
    end
  end

  defp halt_on_ok({:ok, _} = ok), do: {:halt, ok}
  defp halt_on_ok(refusal), do: {:cont, refusal}

  defp existing_atom(string) do
    String.to_existing_atom(string)
  rescue
    ArgumentError -> nil
  end

  defp not_started(nil),
    do:
      "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."

  defp not_started(name),
    do:
      "Cupel is not started under the name #{name}. Add {Cupel, name: #{name}, " <>
        "repo: MyApp.Repo} to your application's supervision tree."

  # Each --min-score becomes {:min_score, {scorer_name, threshold, as_typed}}.
  defp parse(argv) do
    with {switches, [module], []} <- OptionParser.parse(argv, strict: @switches),
         true <- valid_switches?(switches),
         {:ok, switches} <- min_scores(switches) do
      {:ok, module, switches}
    else
      _ -> usage()
    end
  end

  defp valid_switches?(switches) do
    Enum.all?(switches, fn
      {key, text} when key in [:name, :instance] -> text != ""
      {:fail_on_error, _flag} -> true
      {:min_score, _text} -> true
      {_key, n} -> is_integer(n) and n > 0
    end)
  end

  defp min_scores(switches) do
    Enum.reduce_while(switches, {:ok, []}, fn
      {:min_score, text}, {:ok, acc} ->
        case min_score(text) do
          {:ok, parsed} -> {:cont, {:ok, [{:min_score, parsed} | acc]}}
          :error -> {:halt, :error}
        end

      switch, {:ok, acc} ->
        {:cont, {:ok, [switch | acc]}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :error -> :error
    end
  end

  # SCORER=X with X from 0 to 1; the scorer name is everything before the last "=".
  defp min_score(text) do
    with [_, name, number] <- Regex.run(~r/\A(.+)=([^=]+)\z/, text),
         {threshold, ""} when threshold >= 0 and threshold <= 1 <- Float.parse(number) do
      {:ok, {name, threshold, number}}
    else
      _ -> :error
    end
  end

  defp known_scorers(switches, scorers, module) do
    names = scorers |> Enum.map(&Scorer.name/1) |> Enum.uniq()

    case Enum.find(Keyword.get_values(switches, :min_score), fn {name, _, _} ->
           name not in names
         end) do
      nil ->
        :ok

      {name, _, _} ->
        {:refuse,
         "--min-score names #{name}, which is not a scorer of #{inspect(module)} " <>
           "(#{Enum.join(names, ", ")})."}
    end
  end

  defp usage, do: {:refuse, @usage}

  # The module must already exist as an atom: an argument naming no loaded module never
  # creates one.
  defp eval_module(arg) do
    name = String.trim_leading(arg, "Elixir.")

    module =
      try do
        String.to_existing_atom("Elixir." <> name)
      rescue
        ArgumentError -> nil
      end

    if module && eval?(module),
      do: {:ok, module},
      else:
        {:refuse,
         "#{name} does not use Cupel.Eval (use Cupel.Eval, dataset: ..., scorers: ...; def task/1)."}
  end

  defp eval?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :task, 1) and
      function_exported?(module, :dataset, 0) and function_exported?(module, :scorers, 0)
  end

  defp dataset(module, config) do
    {scope, name} = module.dataset()

    case Datasets.get_dataset_by_name(scope, name, config: config) do
      {:ok, dataset} ->
        {:ok, dataset}

      {:error, :not_found} ->
        {:refuse,
         "No dataset #{inspect(name)} in scope #{scope || "none"}. Create it on the Datasets " <>
           "screen, or with Cupel.Datasets.create_dataset/2."}

      {:error, reason} ->
        {:refuse, database(reason)}
    end
  end

  # scorers/0 evaluates the declared entries each time it runs, so a constructor with a bad
  # option (Cupel.Scorers.Judge.new/1) raises here: a refusal, not a crash.
  defp eval_scorers(module) do
    {:ok, module.scorers()}
  rescue
    e -> {:refuse, "#{inspect(module)}.scorers/0 raised: " <> Exception.message(e)}
  catch
    kind, reason ->
      {:refuse, "#{inspect(module)}.scorers/0 failed: " <> Exception.format_banner(kind, reason)}
  end

  defp run_eval(module, dataset, scorers, switches, config, shell) do
    task_version = task_version(module)

    run_opts =
      [
        name: Keyword.get(switches, :name, Eval.default_name(module)),
        task_version: task_version,
        config: config
      ] ++ Keyword.take(switches, [:concurrency, :timeout])

    with {:ok, experiment} <- Evals.run(dataset.id, &module.task/1, scorers, run_opts),
         {:ok, summary} <- Evals.summary(experiment.id, config: config) do
      if is_nil(task_version) and not Keyword.has_key?(switches, :name) and
           experiment.stats.skipped > 0 do
        shell.info(
          "#{inspect(module)} declares no task_version, so this run reused the results of " <>
            "experiment #{experiment.id}. If the task changed, set task_version: in use " <>
            "Cupel.Eval or pass --name."
        )
      end

      print(experiment, dataset, summary, scorers, shell)
      verdict(summary, switches, shell)
    else
      {:error, reason} ->
        shell.error(database(reason))
        1
    end
  end

  # The summary counts the whole experiment, so a resumed run that skips an errored
  # example still fails --fail-on-error. Hardening #12 review 11: an experiment the summary
  # reads as unfinished (another run of it holds examples, or examples were added during
  # this run) has counts and means over part of the dataset, so neither flag can pass on it.
  defp verdict(summary, switches, shell) do
    failed = summary.errors + summary.timeouts

    gated? =
      Keyword.get(switches, :fail_on_error, false) or Keyword.has_key?(switches, :min_score)

    unfinished =
      if gated? and is_nil(summary.finished_at),
        do: [unfinished(summary)],
        else: []

    errors =
      if Keyword.get(switches, :fail_on_error, false) and failed > 0,
        do: ["#{failed} #{plural(failed, "example")} errored or timed out (--fail-on-error)."],
        else: []

    below =
      for {name, threshold, typed} <- Keyword.get_values(switches, :min_score),
          line = below_min(Map.get(summary.means, name), name, threshold, typed),
          do: line

    case unfinished ++ errors ++ below do
      [] ->
        0

      lines ->
        Enum.each(lines, &shell.error/1)
        2
    end
  end

  # The line for a summary whose finished_at is nil. Every example may already have a
  # result while the run that stored the last one has not marked the experiment finished
  # yet (lean review of #12).
  @doc false
  @spec unfinished(%{
          :examples => non_neg_integer(),
          :done => non_neg_integer(),
          optional(atom()) => term()
        }) :: String.t()
  def unfinished(%{examples: examples, done: done}) when done >= examples do
    "The experiment is unfinished: every example has a result, but another run of it is " <>
      "still finishing. Run the command again once it has."
  end

  def unfinished(%{examples: examples, done: done}) do
    missing = examples - done

    "The experiment is unfinished: #{missing} of its #{examples} examples " <>
      "#{if missing == 1, do: "has", else: "have"} no result yet (another run of it holds " <>
      "them, or they were added during this run). Run the command again to finish it."
  end

  defp below_min(nil, name, _threshold, typed),
    do: "#{name}: no scored examples, so --min-score #{typed} is not met."

  defp below_min({mean, _scored}, name, threshold, typed) when mean < threshold,
    do:
      "#{name}: mean #{:erlang.float_to_binary(mean, decimals: 3)} is below --min-score #{typed}."

  defp below_min(_mean, _name, _threshold, _typed), do: nil

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  defp task_version(module) do
    if function_exported?(module, :task_version, 0), do: module.task_version(), else: nil
  end

  defp print(experiment, dataset, summary, scorers, shell) do
    %{run: run, skipped: skipped, errors: errors, timeouts: timeouts} = experiment.stats

    shell.info(
      "Experiment #{experiment.id} #{inspect(experiment.name)} on dataset " <>
        "#{inspect(dataset.name)}: #{run} examples run, #{skipped} already done, " <>
        "#{errors} errors, #{timeouts} timed out."
    )

    for name <- scorers |> Enum.map(&Scorer.name/1) |> Enum.uniq() do
      case Map.get(summary.means, name) do
        {mean, scored} ->
          shell.info(
            "  #{name}: mean #{:erlang.float_to_binary(mean, decimals: 3)} over #{scored} scored"
          )

        nil ->
          shell.info("  #{name}: mean - over 0 scored")
      end
    end

    :ok
  end

  defp database(:timeout),
    do: "Cupel could not finish in time: the database timed out. Run the command again to resume."

  defp database(:unavailable),
    do: "Cupel could not reach the database. Run the command again to resume."

  defp database(:not_started),
    do:
      "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."

  defp database({:invalid_option, key}), do: "The eval declares an invalid #{inspect(key)}."
  defp database(:not_found), do: "The dataset no longer exists."
end
