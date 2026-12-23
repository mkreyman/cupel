defmodule Cupel.Scorers.ExactMatch do
  @moduledoc """
  A built-in `Cupel.Scorer`: `true` when the task's output equals the example's expected
  value, both unwrapped with `Cupel.Example.unwrap/1`. Takes no options.

      use Cupel.Eval, dataset: "tickets", scorers: [Cupel.Scorers.ExactMatch], ...

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # True when the unwrapped output equals the unwrapped expected value
  # (Cupel.Example.unwrap/1 on both sides).

  @behaviour Cupel.Scorer

  alias Cupel.Example

  @impl Cupel.Scorer
  @spec score(Example.t(), term(), keyword()) :: {:ok, boolean(), map()}
  def score(%Example{expected: expected}, output, _opts) do
    {:ok, unwrap(output) == Example.unwrap(expected), %{}}
  end

  defp unwrap(output) when is_map(output) and not is_struct(output), do: Example.unwrap(output)
  defp unwrap(output), do: output
end
