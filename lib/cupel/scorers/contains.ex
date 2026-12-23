defmodule Cupel.Scorers.Contains do
  @moduledoc """
  A built-in `Cupel.Scorer`: `true` when the task's output string contains the example's
  expected string, compared case-insensitively unless `case_sensitive: true`. An output or
  expected value that is not a string scores `false`, with the reason in the details.

      scorers: [{Cupel.Scorers.Contains, case_sensitive: true}]

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # True when the output string contains the expected string, case-insensitively unless
  # opts[:case_sensitive] is true. A value that is not a string scores false with the
  # reason in details.

  @behaviour Cupel.Scorer

  alias Cupel.Example

  @impl Cupel.Scorer
  @spec score(Example.t(), term(), keyword()) :: {:ok, boolean(), map()}
  def score(%Example{expected: expected}, output, opts) do
    case {unwrap(output), Example.unwrap(expected)} do
      {out, exp} when is_binary(out) and is_binary(exp) ->
        {:ok, contains?(out, exp, Keyword.get(opts, :case_sensitive, false)), %{}}

      {out, _} when not is_binary(out) ->
        {:ok, false, %{"error" => "output is not a string"}}

      _ ->
        {:ok, false, %{"error" => "expected is not a string"}}
    end
  end

  defp contains?(out, exp, true), do: String.contains?(out, exp)
  defp contains?(out, exp, _), do: String.contains?(String.downcase(out), String.downcase(exp))

  defp unwrap(output) when is_map(output) and not is_struct(output), do: Example.unwrap(output)
  defp unwrap(output), do: output
end
