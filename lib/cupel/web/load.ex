defmodule Cupel.Web.Load do
  @moduledoc false

  # The one place a dashboard screen turns a store result into a flash. A screen keeps the
  # rows of its last successful load on an error: it updates its assigns only on {:ok, _}.

  import Phoenix.LiveView, only: [put_flash: 3, clear_flash: 2]

  @timeout "Cupel could not load this page in time. Narrow the time range and try again."
  @unavailable "Cupel could not reach the database. Try again in a moment."
  @timeout_no_range "Cupel could not load this page in time. Try again in a moment."
  @no_scopes "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope."

  @doc "The empty-state text for a viewer whose scopes are `[]` (README fixed strings)."
  @spec no_scopes_message() :: String.t()
  def no_scopes_message, do: @no_scopes

  @doc "The flash for a timeout on a screen with a time range."
  @spec timeout_message() :: String.t()
  def timeout_message, do: @timeout

  @doc "The flash for a timeout on a screen with no time range (pass as `:timeout_message`)."
  @spec timeout_no_range_message() :: String.t()
  def timeout_no_range_message, do: @timeout_no_range

  @doc "The flash for an unreachable database."
  @spec unavailable_message() :: String.t()
  def unavailable_message, do: @unavailable

  @doc """
  Returns `{:ok, value, socket}` for `{:ok, value}`, clearing a stale error flash, and
  `{:error, socket}` with the error flash set for `{:error, :timeout | :unavailable}` (any
  other error reads as unavailable). `opts[:timeout_message]` replaces the timeout string.
  """
  @spec result(Phoenix.LiveView.Socket.t(), {:ok, term()} | {:error, term()}, keyword()) ::
          {:ok, term(), Phoenix.LiveView.Socket.t()} | {:error, Phoenix.LiveView.Socket.t()}
  def result(socket, store_result, opts \\ [])

  def result(socket, {:ok, value}, _opts), do: {:ok, value, clear_flash(socket, :error)}

  def result(socket, {:error, :timeout}, opts),
    do: {:error, put_flash(socket, :error, Keyword.get(opts, :timeout_message, @timeout))}

  def result(socket, {:error, _}, _opts), do: {:error, put_flash(socket, :error, @unavailable)}
end
