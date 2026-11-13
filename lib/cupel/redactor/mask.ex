defmodule Cupel.Redactor.Mask do
  @moduledoc """
  A `Cupel.Redactor` that replaces every match of a pattern in the span's strings.

      {Cupel.Redactor.Mask, patterns: [~r/[0-9]{3}-[0-9]{2}-[0-9]{4}/], replacement: "[SSN]"}

  Every match of every regex in `:patterns` is replaced with `:replacement` (default
  `"[REDACTED]"`) in every string value at any depth of `:input`, `:output`, `:attributes`
  and `:error`. Map keys and non-string values are left unchanged, and so are structs. A
  replacement may refer to captures as `\\1`, as in `Regex.replace/4`.

  Build the regexes in `config/runtime.exs` or in application code, not in compile-time
  configuration: on recent OTP releases a compiled regex holds a reference that cannot be
  stored in a compiled config file.
  """

  @behaviour Cupel.Redactor

  @fields [:input, :output, :attributes, :error]

  @impl Cupel.Redactor
  @doc "Replaces the matches of `opts[:patterns]` (default `[]`) with `opts[:replacement]`."
  @spec redact(Cupel.span_map(), keyword()) :: Cupel.span_map()
  def redact(span, opts) do
    case Keyword.get(opts, :patterns, []) do
      [] ->
        span

      patterns ->
        replacement = Keyword.get(opts, :replacement, "[REDACTED]")

        span
        |> Map.take(@fields)
        |> Map.new(fn {field, value} -> {field, mask(value, patterns, replacement)} end)
        |> then(&Map.merge(span, &1))
    end
  end

  defp mask(string, patterns, replacement) when is_binary(string) do
    Enum.reduce(patterns, string, &Regex.replace(&1, &2, replacement))
  end

  defp mask(%_{} = struct, _patterns, _replacement), do: struct

  defp mask(map, patterns, replacement) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, mask(value, patterns, replacement)} end)
  end

  defp mask(list, patterns, replacement) when is_list(list) do
    Enum.map(list, &mask(&1, patterns, replacement))
  end

  defp mask(value, _patterns, _replacement), do: value
end
