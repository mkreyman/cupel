defmodule Cupel.Redactor.Mask.MatchLimitError do
  @moduledoc false
  # Raised by `Cupel.Redactor.Mask.redact/2` when PCRE gives up on a string; the message
  # names the pattern and the PCRE error, never the string.
  defexception [:reason, :source]

  @impl Exception
  def message(%{reason: reason, source: source}) do
    "PCRE stopped with #{inspect(reason)} on pattern #{inspect(source)}; the span is not stored"
  end
end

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

  A pattern that hits PCRE's match or recursion limit on a string (catastrophic
  backtracking, such as `(a|aa)+b` against a long run of `a`) cannot say whether that string
  holds a match. `redact/2` then raises `Cupel.Redactor.Mask.MatchLimitError` rather than
  return the string unmasked, so `Cupel.Redactor.run/2` fails and the span is dropped with
  reason `:redactor_error`. An end user can type such a string, so prefer patterns without
  nested or overlapping alternation under a repeat.
  """

  @behaviour Cupel.Redactor

  alias Cupel.Redactor.Mask.MatchLimitError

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
    Enum.reduce(patterns, string, &replace(&1, &2, replacement))
  end

  defp mask(%_{} = struct, _patterns, _replacement), do: struct

  defp mask(map, patterns, replacement) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, mask(value, patterns, replacement)} end)
  end

  defp mask(list, patterns, replacement) when is_list(list) do
    Enum.map(list, &mask(&1, patterns, replacement))
  end

  defp mask(value, _patterns, _replacement), do: value

  # `Regex.replace/3` reads PCRE's match-limit and recursion-limit errors as "no more
  # matches" and returns the string unmasked. Run the pattern once with `:report_errors`
  # first and raise on an error, so `Cupel.Redactor.run/2` drops the span instead.
  defp replace(regex, string, replacement) do
    case :re.run(string, compiled(regex), [:global, :report_errors, capture: :none]) do
      :nomatch -> string
      :match -> Regex.replace(regex, string, replacement)
      {:error, reason} -> raise MatchLimitError, reason: reason, source: Regex.source(regex)
    end
  end

  # An exported regex (the `E` modifier, Elixir 1.19+) carries no compiled pattern until
  # Regex.import/1 compiles it. Regex.import/1 does not exist before 1.19, and no regex is
  # exported there, so it is called through apply/3 to compile on Cupel's 1.17 floor.
  defp compiled(%Regex{opts: opts} = regex) do
    if :export in opts do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      Regex.re_pattern(apply(Regex, :import, [regex]))
    else
      Regex.re_pattern(regex)
    end
  end
end
