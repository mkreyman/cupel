defmodule Cupel.Test.Router do
  @moduledoc false
  # Two dashboard mounts: /cupel with the test resolver and the session-driven config, and
  # /locked with neither, so it refuses every viewer.

  use Phoenix.Router

  import Cupel.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
  end

  scope "/" do
    pipe_through :browser

    cupel_dashboard "/cupel",
      resolver: Cupel.Test.Resolver,
      config: {Cupel.Test.DashboardConfig, :build, []}

    cupel_dashboard "/locked", as: :cupel_locked
  end
end
