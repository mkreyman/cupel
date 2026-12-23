defmodule Cupel.Scorers.JsonMatch do
  @moduledoc """
  A built-in `Cupel.Scorer`: the fraction (0.0 to 1.0) of keys whose values match between
  the task's output (a map, or a string holding a JSON object) and the example's expected
  map. `keys:` limits the comparison (default every expected key); the details name the
  mismatched keys. The output is compared as JSON, so atom keys match their strings.

      scorers: [{Cupel.Scorers.JsonMatch, keys: ["intent", "priority"]}]

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # The fraction of keys whose values match between the output (a map, or a string holding
  # a JSON object) and the expected map, over opts[:keys] (default every expected key,
  # sorted); details name the mismatched keys. The output is compared as JSON, so atom keys
  # match their strings.

  @behaviour Cupel.Scorer

  alias Cupel.Example

  @impl Cupel.Scorer
  @spec score(Example.t(), term(), keyword()) :: {:ok, float(), map()} | {:error, String.t()}
  def score(%Example{expected: expected}, output, opts) do
    case Example.unwrap(expected) do
      %{} = exp when not is_struct(exp) -> compare(exp, output, keys(exp, opts))
      _ -> {:error, "expected is not a JSON object"}
    end
  end

  defp keys(exp, opts) do
    case Keyword.get(opts, :keys) do
      keys when is_list(keys) -> Enum.map(keys, &to_string/1)
      _ -> exp |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    end
  end

  defp compare(exp, output, keys) do
    case decode(output) do
      {:ok, out} ->
        mismatched = Enum.reject(keys, &(Map.fetch(out, &1) == Map.fetch(exp, &1)))

        {:ok, fraction(length(keys) - length(mismatched), length(keys)),
         %{"mismatched" => mismatched}}

      {:error, reason} ->
        {:ok, 0.0, %{"mismatched" => keys, "error" => reason}}
    end
  end

  defp fraction(_matched, 0), do: 1.0
  defp fraction(matched, total), do: matched / total

  defp decode(output) when is_binary(output) do
    case Jason.decode(output) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _} -> {:error, "output is not a JSON object"}
      {:error, _} -> {:error, "output is not JSON"}
    end
  end

  # A map round-trips through JSON so its keys and values compare as stored JSON would.
  defp decode(%{} = output) when not is_struct(output) do
    case Jason.encode(output) do
      {:ok, json} -> decode(json)
      {:error, _} -> {:error, "output is not JSON"}
    end
  end

  defp decode(_output), do: {:error, "output is not a JSON object"}
end
