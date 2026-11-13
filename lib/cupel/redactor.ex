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

  ## Writing a redactor

  A redactor is a module with `redact(span_map, opts)` that returns the span map with the
  sensitive parts changed. The built-ins change only `:input`, `:output`, `:attributes` and
  `:error`; a custom redactor may change any field, and the store rejects a span it broke.

  A redactor that raises, throws, exits or returns something other than a map fails the
  span: Cupel drops it rather than store it unredacted.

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
