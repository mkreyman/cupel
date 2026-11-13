defmodule Cupel.Redactor do
  @moduledoc """
  Redaction runs on every span before it is stored, so redacted content never reaches the
  database.

  Configure redactors on the child spec, in the order they run:

      {Cupel,
       repo: MyApp.Repo,
       redactors: [
         {Cupel.Redactor.DropKeys, keys: ["api_key", "authorization"]},
         {Cupel.Redactor.Mask, patterns: [~r/[0-9]{3}-[0-9]{2}-[0-9]{4}/]},
         {Cupel.Redactor.HashContent, salt: "a secret of your own"}
       ]}

  A bare module is the same as `{module, []}`. Each entry's module must define `redact/2`;
  Cupel refuses to start otherwise.

  Redaction runs in the process that records the span, before the span is handed to the
  writer, so no Cupel process ever holds unredacted span content. Truncation to
  `:max_field_bytes` runs after it.

  ## What the built-ins touch

  | redactor | `:input`, `:output` | `:attributes` | `:error` |
  | --- | --- | --- | --- |
  | `Cupel.Redactor.DropKeys` | removes entries by key, any depth, also inside strings that hold a JSON object or array | the same | untouched (a string has no keys) |
  | `Cupel.Redactor.Mask` | replaces matches in every string, any depth | the same | the same |
  | `Cupel.Redactor.HashContent` | hashes every string, map keys included (a message's own keys, a known role and a part's type name stay); numbers and dates on request | hashes every string except under its allowlist of call-identifying keys | hashed |

  None of them touches `:name`, `:model`, `:provider`, `:scope`, the ids, kind, status,
  times, token counts or cost.

  ## Datasets and experiment results

  The same redactors, then the same truncation, run over what an eval stores: an
  example's `input`, `expected` and `metadata` added with `Cupel.Datasets.add_example/3`,
  and a result's `output`, `error` and every scorer's details and error. Each is handed to
  the redactors as a span map (`kind: :other`, name `"cupel.example"` or `"cupel.result"`):
  an example's `input` as `:input`, `expected` as `:output` and `metadata` as
  `:attributes`; a result's output as `:output`, its error as `:error` and its scores as
  `:attributes` (`%{"scores" => scores}`). An example copied from a span is not redacted
  again: its content was redacted when the span was stored. With `HashContent`, an added
  example's text is stored hashed, so an eval task cannot read it; for evals over
  sensitive data, `Mask` or `DropKeys` keep the rest readable.

  ## Writing a redactor

  A redactor is a module with `redact(span_map, opts)` that returns the span map with the
  sensitive parts changed. The built-ins change only `:input`, `:output`, `:attributes` and
  `:error`; a custom redactor may change any field, and the store rejects a span it broke.

  A redactor that raises, throws, exits or returns something other than a map fails the
  span: Cupel drops it rather than store it unredacted. On an example it fails the
  `add_example/3` call, and on a result it stores the result as an error with no output.

  A redactor runs in the process that records the span (the host's request), with no time
  limit, so it must bound its own work: a slow one delays that request, and one that never
  returns blocks it.

  With no redactor configured, Cupel logs once at start, at warning level:
  "No redactor is configured. Message content is stored as sent."
  """

  @no_redactor_warning "No redactor is configured. Message content is stored as sent."

  @typedoc "A configured redactor: its module and the options passed to its `redact/2`."
  @type entry :: {module(), keyword()}

  @typedoc """
  Why a redactor failed: the exception it raised, `{:throw, value}`, `{:exit, reason}`, or
  `{:bad_return, value}` when it returned something other than a map.
  """
  @type reason :: Exception.t() | {:throw | :exit | :bad_return, term()}

  @doc "Returns `span_map` with its sensitive content removed, masked or hashed."
  @callback redact(Cupel.span_map(), keyword()) :: Cupel.span_map()

  @doc """
  Runs `redactors` over `span_map` in list order, each receiving the previous one's result.

  Returns `{:ok, redacted_span_map}`, or `{:error, {module, reason}}` for the first
  redactor that fails; no span map is returned then, so a failed span is never stored.
  """
  @spec run(Cupel.span_map(), [entry()]) ::
          {:ok, Cupel.span_map()} | {:error, {module(), reason()}}
  def run(span_map, redactors) when is_list(redactors) do
    Enum.reduce_while(redactors, {:ok, span_map}, fn {module, opts}, {:ok, span} ->
      case call(module, span, opts) do
        {:ok, redacted} -> {:cont, {:ok, redacted}}
        {:error, reason} -> {:halt, {:error, {module, reason}}}
      end
    end)
  end

  @doc """
  The warning logged at start when no redactor is configured, also shown as a banner on the
  trace list.
  """
  @spec no_redactor_warning() :: String.t()
  def no_redactor_warning, do: @no_redactor_warning

  defp call(module, span, opts) do
    case module.redact(span, opts) do
      redacted when is_map(redacted) -> {:ok, redacted}
      other -> {:error, {:bad_return, other}}
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, value -> {:error, {kind, value}}
  end
end
