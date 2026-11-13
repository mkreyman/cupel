defmodule Cupel.Test.RaisingRedactor do
  @moduledoc false
  # A redactor that always raises, so a test can prove a failed redaction drops the span.
  @behaviour Cupel.Redactor

  @impl Cupel.Redactor
  def redact(_span, _opts), do: raise("redactor failed")
end
