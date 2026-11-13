defmodule Cupel.Test.HostCode do
  @moduledoc false
  # Code of the host application in tests: compiled into the :cupel app, as the test repo
  # is, so Cupel.ErrorText counts a raise here as the host app's own text (hardening #12
  # review 1). A raise in a test file's anonymous function is in no application.

  @spec fail!(String.t()) :: no_return()
  def fail!(message), do: raise(message)

  @spec raise!(module(), keyword() | String.t()) :: no_return()
  def raise!(module, attributes), do: raise(module, attributes)
end
