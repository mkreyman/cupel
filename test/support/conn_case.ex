defmodule Cupel.ConnCase do
  @moduledoc false
  # A dashboard test: Cupel.DataCase's sandbox setup plus Phoenix.ConnTest and
  # Phoenix.LiveViewTest against Cupel.Test.Endpoint. The viewer and the config come from
  # the conn's session (init_test_session/2 with "cupel_test_viewer" and
  # "cupel_test_config"), so tests run async: true and write no global state.

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      @endpoint Cupel.Test.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import Cupel.Fixtures
      import Cupel.DataCase, only: [unique_name: 0]
      import Cupel.ConnCase

      alias Cupel.Test.Repo
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(Cupel.Test.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "A conn whose session holds the test resolver's viewer and the config overrides."
  @spec viewer_conn(Plug.Conn.t(), map(), map() | keyword()) :: Plug.Conn.t()
  def viewer_conn(conn, viewer, config_overrides \\ %{}) do
    Plug.Test.init_test_session(conn,
      cupel_test_viewer: viewer,
      cupel_test_config: config_overrides
    )
  end
end
