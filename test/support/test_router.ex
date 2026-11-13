defmodule Cupel.Test.Router do
  @moduledoc false
  # Three dashboard mounts: /cupel with the test resolver and the session-driven config, and
  # /locked with neither, so it refuses every viewer; /unstarted reads an instance that
  # never runs, through the default :config builder.

  use Phoenix.Router

  import Cupel.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
  end

  # The MCP mount: the session carries the test viewer and config, and nothing parses the
  # body, so Cupel reads it itself.
  pipeline :mcp do
    plug :fetch_session
  end

  scope "/" do
    pipe_through :mcp

    cupel_mcp "/mcp",
      resolver: Cupel.Test.Resolver,
      config: {Cupel.Test.DashboardConfig, :build, []}

    cupel_mcp "/mcp-locked"

    # G7: a mount that also accepts browser requests from one other origin.
    cupel_mcp "/mcp-origins",
      resolver: Cupel.Test.Resolver,
      config: {Cupel.Test.DashboardConfig, :build, []},
      allowed_origins: ["https://agent.example"]

    # A dev mount (US-1.21). The macro reads Mix.env, :test here, and would make it a
    # locked mount, so the options are built for :dev directly.
    forward "/dev-mcp",
            Cupel.MCP.Plug,
            Cupel.Router.__mcp_options__(
              [allow_dev: true, config: {Cupel.Test.DashboardConfig, :build, []}],
              :dev,
              "/dev-mcp"
            )
  end

  scope "/" do
    pipe_through :browser

    cupel_dashboard "/cupel",
      resolver: Cupel.Test.Resolver,
      config: {Cupel.Test.DashboardConfig, :build, []},
      now: {Cupel.Test.Clock, :now, []}

    cupel_dashboard "/locked", as: :cupel_locked

    # The default :config builder pointed at an instance no test starts.
    cupel_dashboard "/unstarted",
      resolver: Cupel.Test.Resolver,
      config: {Cupel.Web.Auth, :default_config, [:cupel_test_never_started]},
      as: :cupel_unstarted
  end
end
