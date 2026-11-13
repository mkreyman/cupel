defmodule Cupel.Test.HostCode do
  @moduledoc false
  # Code of the host application in tests: compiled into the :cupel app, as the test repo
  # is, so Cupel.ErrorText counts a raise here as the host app's own text (hardening #12
  # review 1). A raise in a test file's anonymous function is in no application.

  defmodule HostError do
    @moduledoc false
    # An exception the host app defines: its own message/1 is host text.
    defexception [:message]
  end

  defmodule BadMessageError do
    @moduledoc false
    # A host exception whose message/1 raises.
    defexception [:secret]
    @impl Exception
    def message(_), do: raise("nope")
  end

  @spec fail!(String.t()) :: no_return()
  def fail!(message), do: raise(message)

  @spec raise!(module(), keyword() | String.t()) :: no_return()
  def raise!(module, attributes), do: raise(module, attributes)

  @spec reraise!(Exception.t()) :: no_return()
  def reraise!(exception), do: raise(exception)
end
