defmodule Cupel.DataCase do
  @moduledoc false
  # A test that touches the database. Each test owns its sandbox connection, so data tests
  # run async: true. Configuration is passed in (Cupel.Fixtures.config/1), never written to
  # the application environment.

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import Cupel.Fixtures
      import Cupel.DataCase
      alias Cupel.Test.Repo
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(Cupel.Test.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  @doc "A unique instance name for a test that starts its own Cupel."
  @spec unique_name() :: atom()
  def unique_name, do: :"cupel_#{System.unique_integer([:positive])}"
end
