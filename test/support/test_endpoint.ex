defmodule Cupel.Test.Endpoint do
  @moduledoc false
  # A port-less endpoint the dashboard's ConnCase and LiveView tests dispatch through.
  # Started once in test_helper.exs; configured in config/test.exs.

  use Phoenix.Endpoint, otp_app: :cupel

  @session_options [
    store: :cookie,
    key: "_cupel_test_key",
    signing_salt: "cupel-test-session"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug Cupel.Test.Router
end

defmodule Cupel.Test.ErrorHTML do
  @moduledoc false
  # Renders an error status as its text, so a test that hits a 500 sees it plainly.

  @spec render(String.t(), map()) :: String.t()
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end
