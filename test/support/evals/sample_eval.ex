defmodule Cupel.Test.FunScorer do
  @moduledoc false
  # A scorer over a function, declared as a remote call that builds a closure, the way
  # Cupel.Scorers.Judge.new/1 is (US-1.15).
  @behaviour Cupel.Scorer

  @spec new(keyword()) :: {module(), keyword()}
  def new(opts), do: {__MODULE__, opts}

  @impl Cupel.Scorer
  def score(example, output, opts), do: Keyword.fetch!(opts, :fun).(example, output)
end

defmodule Cupel.Test.SampleEval do
  @moduledoc false
  # mix cupel.eval's test eval: dataset "sample-eval" in the nil scope, no task_version.
  alias Cupel.Test.FunScorer

  use Cupel.Eval,
    dataset: "sample-eval",
    scorers: [
      Cupel.Scorers.ExactMatch,
      FunScorer.new(fun: fn _example, _output -> {:ok, 1.0, %{}} end)
    ]

  @impl Cupel.Eval
  def task(%{"q" => q}), do: {:ok, q}
  def task(_input), do: {:error, :no_question}
end

defmodule Cupel.Test.MissingDatasetEval do
  @moduledoc false
  use Cupel.Eval, dataset: {"t9", "no-such-dataset"}, scorers: [], task_version: "v1"

  @impl Cupel.Eval
  def task(input), do: {:ok, input}
end

defmodule Cupel.Test.BadScorerEval do
  @moduledoc false
  # Declares a scorer module that does not implement Cupel.Scorer.
  use Cupel.Eval, dataset: "sample-eval", scorers: [Cupel.Test.Shell]

  @impl Cupel.Eval
  def task(input), do: {:ok, input}
end

defmodule Cupel.Test.RaisingScorersEval do
  @moduledoc false
  # A Judge entry with a bad option: Judge.new/1 raises when scorers/0 runs (G20).
  alias Cupel.Scorers.Judge

  use Cupel.Eval,
    dataset: "sample-eval",
    scorers: [Judge.new(judge_fn: fn _prompt -> {:ok, "{}"} end, rubric: 1)]

  @impl Cupel.Eval
  def task(input), do: {:ok, input}
end

defmodule Cupel.Test.Shell do
  @moduledoc false
  # A Mix.shell-shaped module that sends each line to the calling process, so a test reads
  # the CLI's output without touching the global Mix.shell.
  @spec info(IO.chardata()) :: :ok
  def info(line) do
    send(self(), {:shell, :info, IO.chardata_to_string(line)})
    :ok
  end

  @spec error(IO.chardata()) :: :ok
  def error(line) do
    send(self(), {:shell, :error, IO.chardata_to_string(line)})
    :ok
  end
end
