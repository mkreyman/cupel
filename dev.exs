# The demo host: `mix dev` runs this file (`mix run --no-halt dev.exs`) and serves the
# dashboard at http://localhost:4040/cupel. It is a host application, not library code, so
# it configures its own endpoint and repo through the application environment.
#
#   /cupel         allow_dev: true, so every viewer sees every scope (dev only)
#   /cupel-locked  no resolver, so every viewer gets the 403 page
#
# Seed data comes with the screen stories (US-1.11, US-1.12). PORT overrides 4040 and
# DATABASE_URL the demo database.

Logger.configure(level: :info)

port = String.to_integer(System.get_env("PORT", "4040"))

Application.put_env(:cupel, Demo.Repo,
  url: System.get_env("DATABASE_URL", "postgres://postgres:postgres@localhost/cupel_dev"),
  pool_size: 5
)

Application.put_env(:cupel, DemoWeb.Endpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("cupel-demo-secret-key-base-", 4),
  live_view: [signing_salt: "cupel-demo-salt"],
  http: [ip: {127, 0, 0, 1}, port: port],
  adapter: Bandit.PhoenixAdapter,
  server: true,
  debug_errors: true,
  check_origin: false,
  pubsub_server: Demo.PubSub
)

defmodule Demo.Repo do
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end

defmodule DemoWeb.Redirect do
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    conn
    |> Phoenix.Controller.redirect(to: Keyword.fetch!(opts, :to))
    |> Plug.Conn.halt()
  end
end

defmodule DemoWeb.Router do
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

    cupel_dashboard "/cupel", allow_dev: true
    cupel_dashboard "/cupel-locked", as: :cupel_locked
  end

  get "/", DemoWeb.Redirect, to: "/cupel"
end

defmodule DemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :cupel

  @session_options [store: :cookie, key: "_cupel_demo_key", signing_salt: "cupel-demo"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug Plug.Session, @session_options
  plug DemoWeb.Router
end

repo_config = Demo.Repo.config()

case Ecto.Adapters.Postgres.storage_up(repo_config) do
  :ok -> :ok
  {:error, :already_up} -> :ok
  {:error, reason} -> raise "could not create the demo database: #{inspect(reason)}"
end

Task.async(fn ->
  children = [
    Demo.Repo,
    {Phoenix.PubSub, name: Demo.PubSub},
    {Cupel, repo: Demo.Repo},
    DemoWeb.Endpoint
  ]

  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
  IO.puts("Cupel demo: http://localhost:#{port}/cupel")
  Process.sleep(:infinity)
end)
|> Task.await(:infinity)
