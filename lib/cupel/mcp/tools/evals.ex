defmodule Cupel.MCP.Tools.Evals do
  @moduledoc false

  # The MCP eval tools (US-1.20), as data, and their handlers: list_datasets,
  # add_span_to_dataset, list_experiments, experiment_summary and compare_experiments.
  # Cupel.MCP.Tools lists them on every mount after the trace tools. Every call goes through
  # Cupel.Datasets or Cupel.Evals with the viewer's scopes and the instance's
  # dashboard_query_timeout. The only write is add_span_to_dataset's copy (and, for a new
  # name, the dataset it creates), both idempotent on their unique keys.

  alias Cupel.{Datasets, Evals, Example}
  alias Cupel.MCP.Tools
  alias Cupel.Web.Experiments

  @span_gone "This span is no longer stored, so it cannot be added."
  @trace_changed "This span's trace changed since the page loaded. Reload the trace and try again."
  @no_dataset "No dataset with that id is visible to you."
  @no_experiment "No experiment with that id is visible to you."
  @different "These experiments ran on different datasets, so they cannot be compared."
  @omitted "omitted: mcp_include_content is false"
  @one_of "Give dataset_id or dataset_name."
  @not_both "Give dataset_id or dataset_name, not both."
  @blank_name "Invalid argument dataset_name: must not be blank."
  @bad_name "Invalid argument dataset_name: Cupel cannot store this name."
  # compare/3 is read this many examples a page while looking for changed rows.
  @compare_page 200

  @doc "The five eval tools."
  @spec tools() :: [Tools.tool()]
  def tools do
    [
      %{
        name: "list_datasets",
        description: "Datasets you can see, newest first, with their example counts.",
        inputSchema: Tools.object(page_schema()),
        handler: {__MODULE__, :list_datasets},
        list_key: :datasets
      },
      %{
        name: "add_span_to_dataset",
        description:
          "Copy a stored span's input and output into a dataset as an example. Give " <>
            "dataset_id, or dataset_name to use or create a dataset in the span's scope. " <>
            "A repeat returns the existing example.",
        inputSchema:
          Tools.object(
            %{
              "trace_id" => %{type: "string"},
              "span_id" => %{type: "string"},
              "dataset_id" => %{type: "integer", minimum: 1},
              "dataset_name" => %{type: "string"}
            },
            ["trace_id", "span_id"]
          ),
        handler: {__MODULE__, :add_span_to_dataset},
        list_key: nil
      },
      %{
        name: "list_experiments",
        description:
          "Experiments newest first, with status (running, finished, stopped) and result " <>
            "count. Filter by dataset_id.",
        inputSchema:
          Tools.object(Map.put(page_schema(), "dataset_id", %{type: "integer", minimum: 1})),
        handler: {__MODULE__, :list_experiments},
        list_key: :experiments
      },
      %{
        name: "experiment_summary",
        description:
          "One experiment's example, result, error and timeout counts and the mean " <>
            "score per scorer.",
        inputSchema:
          Tools.object(%{"experiment_id" => %{type: "integer", minimum: 1}}, ["experiment_id"]),
        handler: {__MODULE__, :experiment_summary},
        list_key: nil
      },
      %{
        name: "compare_experiments",
        description:
          "Two experiments over one dataset, example by example, with each output and " <>
            "its scores. By default only the examples whose scores differ.",
        inputSchema:
          Tools.object(
            %{
              "a_id" => %{type: "integer", minimum: 1},
              "b_id" => %{type: "integer", minimum: 1},
              "only_changed" => %{type: "boolean", default: true},
              "limit" => %{type: "integer", minimum: 1, maximum: 50, default: 20}
            },
            ["a_id", "b_id"]
          ),
        handler: {__MODULE__, :compare_experiments},
        list_key: :rows
      }
    ]
  end

  defp page_schema do
    %{
      "limit" => %{type: "integer", minimum: 1, maximum: 50, default: 20},
      "offset" => %{type: "integer", minimum: 0, default: 0}
    }
  end

  ## list_datasets

  @doc false
  @spec list_datasets(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def list_datasets(args, context) do
    opts = opts(context)
    page = [limit: args["limit"], offset: args["offset"]]

    with {:ok, datasets} <- Datasets.list_datasets(opts ++ page),
         {:ok, total} <- Datasets.count_datasets(opts) do
      {:ok, %{datasets: Enum.map(datasets, &dataset_row/1), total: total}}
    else
      error -> store_error(error)
    end
  end

  defp dataset_row(dataset) do
    %{
      id: dataset.id,
      name: dataset.name,
      scope: dataset.scope,
      description: dataset.description,
      example_count: dataset.example_count || 0
    }
  end

  ## add_span_to_dataset

  @doc false
  @spec add_span_to_dataset(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def add_span_to_dataset(%{"dataset_id" => _, "dataset_name" => _}, _context),
    do: {:tool_error, @not_both}

  def add_span_to_dataset(%{"dataset_id" => id} = args, context),
    do: copy(id, args, context)

  def add_span_to_dataset(%{"dataset_name" => name} = args, context) do
    case String.trim(name) do
      "" -> {:tool_error, @blank_name}
      name -> add_by_name(name, args, context)
    end
  end

  def add_span_to_dataset(_args, _context), do: {:tool_error, @one_of}

  # The dashboard's new-dataset path: the scope is the stored span's effective scope (its
  # own, or its trace root's), never an argument; a name already taken in that scope is
  # that dataset.
  defp add_by_name(name, %{"trace_id" => trace_id, "span_id" => span_id} = args, context) do
    opts = opts(context)

    with {:ok, scope} <- effective_scope(trace_id, span_id, opts),
         {:ok, dataset_id} <- dataset_named(scope, name, opts) do
      copy(dataset_id, args, context)
    end
  end

  # One indexed read, not get_trace: a span past get_trace's span cap still has a scope.
  defp effective_scope(trace_id, span_id, opts) do
    case Datasets.span_scope(trace_id, span_id, opts) do
      {:ok, scope} -> {:ok, scope}
      {:error, :span_not_found} -> {:tool_error, @span_gone}
      error -> store_error(error)
    end
  end

  defp dataset_named(scope, name, opts) do
    case Datasets.create_dataset(%{scope: scope, name: name}, opts) do
      {:ok, dataset} ->
        {:ok, dataset.id}

      {:error, %Ecto.Changeset{} = changeset} ->
        if taken?(changeset),
          do: existing_named(scope, name, opts),
          else: {:tool_error, @bad_name}

      error ->
        store_error(error)
    end
  end

  defp taken?(changeset) do
    Enum.any?(changeset.errors, fn {field, {_message, meta}} ->
      field == :name and meta[:constraint] == :unique
    end)
  end

  defp existing_named(scope, name, opts) do
    case Datasets.get_dataset_by_name(scope, name, opts) do
      {:ok, dataset} -> {:ok, dataset.id}
      {:error, :not_found} -> {:tool_error, @no_dataset}
      error -> store_error(error)
    end
  end

  defp copy(dataset_id, %{"trace_id" => trace_id, "span_id" => span_id}, context) do
    case Datasets.copy_span_to_dataset(dataset_id, trace_id, span_id, opts(context)) do
      {:ok, example, outcome} ->
        {:ok, %{dataset_id: dataset_id, example_id: example.id, outcome: Atom.to_string(outcome)}}

      {:error, :span_not_found} ->
        {:tool_error, @span_gone}

      {:error, :scope_mismatch} ->
        {:tool_error, @trace_changed}

      {:error, :not_found} ->
        {:tool_error, @no_dataset}

      error ->
        store_error(error)
    end
  end

  ## list_experiments and experiment_summary

  @doc false
  @spec list_experiments(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def list_experiments(args, context) do
    opts = opts(context) ++ if(id = args["dataset_id"], do: [dataset_id: id], else: [])
    page = [limit: args["limit"], offset: args["offset"]]

    with {:ok, experiments} <- Evals.list_experiments(opts ++ page),
         {:ok, total} <- Evals.count_experiments(opts) do
      {:ok, %{experiments: Enum.map(experiments, &experiment_row/1), total: total}}
    else
      error -> store_error(error)
    end
  end

  defp experiment_row(experiment) do
    %{
      id: experiment.id,
      name: experiment.name,
      dataset_id: experiment.dataset_id,
      task_version: experiment.task_version,
      status: status(experiment),
      started_at: iso8601(experiment.started_at),
      results: experiment.result_count || 0
    }
  end

  @doc false
  @spec experiment_summary(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def experiment_summary(%{"experiment_id" => id}, context) do
    case Evals.summary(id, opts(context)) do
      {:ok, summary} ->
        {:ok,
         %{
           examples: summary.examples,
           done: summary.done,
           errors: summary.errors,
           timeouts: summary.timeouts,
           means:
             Map.new(summary.means, fn {name, {mean, n}} -> {name, %{mean: mean, scored: n}} end),
           status: status(summary),
           finished_at: iso8601(summary.finished_at)
         }}

      {:error, :not_found} ->
        {:tool_error, @no_experiment}

      error ->
        store_error(error)
    end
  end

  # The screens' status rule; Experiments.status/1 is specified on exactly these two keys.
  defp status(experiment_or_summary) do
    experiment_or_summary
    |> Map.take([:finished_at, :stalled])
    |> Experiments.status()
    |> Atom.to_string()
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = at), do: DateTime.to_iso8601(at)

  ## compare_experiments

  @doc false
  @spec compare_experiments(map(), Tools.context()) :: {:ok, map()} | {:tool_error, String.t()}
  def compare_experiments(%{"a_id" => a, "b_id" => b} = args, context) do
    %{"only_changed" => only_changed?, "limit" => limit} = args
    content? = context.config.mcp_include_content

    case collect(a, b, only_changed?, limit, opts(context), 0, []) do
      {:ok, rows, more?} ->
        rows = Enum.map(rows, &compare_row(&1, content?))
        payload = %{rows: rows, total: length(rows)}
        {:ok, if(more?, do: Map.put(payload, :more, true), else: payload)}

      {:error, :not_found} ->
        {:tool_error, @no_experiment}

      {:error, :different_datasets} ->
        {:tool_error, @different}

      error ->
        store_error(error)
    end
  end

  # Reads compare/3 a page at a time until `limit` rows are kept or the dataset ends: one
  # read per 200 examples, each under dashboard_query_timeout. 200 is compare/3's own page
  # cap, so a short page means the dataset ended. `more?` is true when the dataset may hold
  # further matching rows past those returned.
  defp collect(a, b, only_changed?, limit, opts, offset, acc) do
    page_size = if only_changed?, do: @compare_page, else: limit - length(acc)

    case Evals.compare(a, b, opts ++ [limit: page_size, offset: offset]) do
      {:ok, page} ->
        kept = acc ++ if(only_changed?, do: Enum.filter(page, &changed?/1), else: page)
        last_page? = length(page) < page_size

        cond do
          length(kept) >= limit -> {:ok, Enum.take(kept, limit), more?(kept, limit, last_page?)}
          last_page? -> {:ok, kept, false}
          true -> collect(a, b, only_changed?, limit, opts, offset + page_size, kept)
        end

      error ->
        error
    end
  end

  # Past the limit there are more rows for certain; at the limit exactly, there may be more
  # unless this was the dataset's last page.
  defp more?(kept, limit, last_page?), do: length(kept) > limit or not last_page?

  # Some scorer's score differs between a and b; a scorer on one side only counts.
  defp changed?(%{a: a, b: b}) do
    a_scores = scores(a)
    b_scores = scores(b)
    names = Enum.uniq(Map.keys(a_scores) ++ Map.keys(b_scores))
    Enum.any?(names, &(score(a_scores, &1) != score(b_scores, &1)))
  end

  defp scores(nil), do: %{}
  defp scores(%{scores: scores}) when is_map(scores), do: scores
  defp scores(_result), do: %{}

  # The score as a float, :none when the scorer is absent, :error when it failed.
  defp score(scores, name) do
    case Map.fetch(scores, name) do
      {:ok, %{"score" => score}} when is_number(score) -> score / 1
      {:ok, _} -> :error
      :error -> :none
    end
  end

  defp compare_row(%{example: example, a: a, b: b}, content?) do
    %{
      example_id: example.id,
      input: content(Example.unwrap(example.input || %{}), content?),
      expected: content(Example.unwrap(example.expected || %{}), content?),
      a: side(a, content?),
      b: side(b, content?)
    }
  end

  defp side(nil, _content?), do: nil

  defp side(result, content?) do
    output = if result.output, do: Example.unwrap(result.output)

    %{
      status: result.status && Atom.to_string(result.status),
      output: content(output, content?),
      scores: result.scores || %{},
      error: result.error
    }
  end

  defp content(value, true), do: value
  defp content(_value, false), do: @omitted

  ## Options

  defp opts(context) do
    [
      config: context.config,
      scopes: context.scopes,
      timeout: context.config.dashboard_query_timeout
    ]
  end

  defp store_error(error), do: Tools.store_error(error, :no_range)
end
