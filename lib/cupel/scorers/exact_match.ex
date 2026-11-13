defmodule Cupel.Scorers.ExactMatch do
  @moduledoc false

  # True when the unwrapped output equals the unwrapped expected value
  # (Cupel.Example.unwrap/1 on both sides).

  @behaviour Cupel.Scorer

  alias Cupel.Example

  @impl Cupel.Scorer
  def score(%Example{expected: expected}, output, _opts) do
    {:ok, unwrap(output) == Example.unwrap(expected), %{}}
  end

  defp unwrap(output) when is_map(output) and not is_struct(output), do: Example.unwrap(output)
  defp unwrap(output), do: output
end
