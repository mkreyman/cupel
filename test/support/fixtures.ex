defmodule Cupel.Fixtures do
  @moduledoc false
  # Fixtures return plain maps and structs and insert nothing; insertion is Cupel.Store's job.

  alias Cupel.Config

  @doc "A validated config for Cupel.Test.Repo, without writing :persistent_term."
  @spec config(keyword()) :: Config.t()
  def config(overrides \\ []) do
    Config.validate!(Keyword.merge([repo: Cupel.Test.Repo], overrides))
  end

  @doc """
  Waits, without sleeping, until the Guardian of instance `name` has started its work tree:
  `:sys.get_state/1` on the Guardian returns only after its handle_continue ran.
  Returns the writer's pid.
  """
  @spec await_work_tree(atom()) :: pid() | nil
  def await_work_tree(name) do
    _ = :sys.get_state(Module.concat(name, Guardian))
    Process.whereis(Module.concat(name, Writer))
  end

  @doc "One span map with random ids; `attrs` override any key."
  @spec span(keyword() | map()) :: Cupel.span_map()
  def span(attrs \\ []) do
    base = %{
      trace_id: hex_id(16),
      span_id: hex_id(8),
      parent_span_id: nil,
      scope: nil,
      kind: :llm,
      name: "span",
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
      started_at: DateTime.utc_now(),
      duration_us: nil,
      attributes: %{}
    }

    Map.merge(base, Map.new(attrs))
  end

  @doc """
  The spans of one trace: `opts[:spans]` (default 3) spans sharing one trace id, the first
  the root and the rest its children. Every other option is applied to every span.
  """
  @spec trace(keyword()) :: [Cupel.span_map()]
  def trace(opts \\ []) do
    {count, shared} = Keyword.pop(opts, :spans, 3)
    trace_id = Keyword.get(shared, :trace_id, hex_id(16))
    shared = Keyword.put(shared, :trace_id, trace_id)
    root = span(Keyword.merge(shared, parent_span_id: nil, name: "root"))

    children =
      for i <- 1..(count - 1)//1 do
        span(Keyword.merge(shared, parent_span_id: root.span_id, name: "child-#{i}"))
      end

    [root | children]
  end

  @doc """
  Attributes for `Cupel.Datasets.create_dataset/2`: a unique name, no scope and no
  description unless `attrs` override them.
  """
  @spec dataset(keyword() | map()) :: map()
  def dataset(attrs \\ []) do
    Map.merge(
      %{scope: nil, name: "dataset-#{System.unique_integer([:positive])}", description: nil},
      Map.new(attrs)
    )
  end

  @doc "Attributes for `Cupel.Datasets.add_example/3`; `attrs` override any key."
  @spec example(keyword() | map()) :: map()
  def example(attrs \\ []) do
    n = System.unique_integer([:positive])

    Map.merge(
      %{input: %{"q" => "question #{n}"}, expected: %{"value" => "answer #{n}"}, metadata: %{}},
      Map.new(attrs)
    )
  end

  @doc """
  A cupel_experiments row for `Repo.insert_all(Cupel.Experiment, [row])`: `:dataset_id`
  must be given; a unique name, started now.
  """
  @spec experiment(keyword() | map()) :: map()
  def experiment(attrs \\ []) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        scope: nil,
        name: "experiment-#{System.unique_integer([:positive])}",
        task_version: nil,
        metadata: %{},
        started_at: now,
        finished_at: nil,
        inserted_at: now,
        updated_at: now
      },
      Map.new(attrs)
    )
  end

  @doc """
  A cupel_results row for `Repo.insert_all(Cupel.Result, [row])`: `:experiment_id` and
  `:example_id` must be given; an ok result with output "ok" and no scores.
  """
  @spec result(keyword() | map()) :: map()
  def result(attrs \\ []) do
    Map.merge(
      %{
        output: %{"value" => "ok"},
        scores: %{},
        status: :ok,
        error: nil,
        duration_us: 1_000,
        inserted_at: DateTime.utc_now()
      },
      Map.new(attrs)
    )
  end

  @doc "A random lowercase hex id of `bytes` bytes (16 for a trace id, 8 for a span id)."
  @spec hex_id(pos_integer()) :: String.t()
  def hex_id(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
