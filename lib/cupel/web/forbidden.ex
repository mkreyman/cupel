defmodule Cupel.Web.Forbidden do
  @moduledoc false

  # `<path>/forbidden`: answers 403 with the reason the viewer was refused. A LiveView's
  # first render cannot set a non-200 status, so Cupel.Web.Auth redirects here. The access
  # check runs again on this request to pick the string; a viewer it allows is sent back to
  # the mount root.

  @behaviour Plug

  use Phoenix.Component

  import Plug.Conn

  alias Cupel.Web.{Assets, Auth}
  alias Phoenix.HTML.Safe

  @impl Plug
  def init(access), do: access

  @impl Plug
  def call(conn, access) do
    case Auth.check(conn, access) do
      %{"allowed" => true} ->
        conn
        |> put_resp_header("location", access.path)
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(302, "")
        |> halt()

      %{"reason" => reason} ->
        body =
          %{message: Auth.message(reason), path: access.path}
          |> page()
          |> Safe.to_iodata()

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(status(reason), body)
        |> halt()
    end
  end

  # A missing Cupel instance is the host's setup, not the viewer's access: 503, so a
  # monitor reads it as "service unavailable" rather than a refusal.
  defp status(:not_started), do: 503
  defp status(_refusal), do: 403

  attr :message, :string, required: true
  attr :path, :string, required: true

  defp page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Cupel</title>
        <link rel="stylesheet" href={asset_path(@path, :css)} />
      </head>
      <body class="cupel">
        <header class="cupel-header">
          <span class="cupel-brand">Cupel</span>
        </header>
        <div class="cupel-forbidden-wrap">
          <div id="cupel-forbidden" role="alert">
            <p>{@message}</p>
          </div>
        </div>
      </body>
    </html>
    """
  end

  defp asset_path(path, kind),
    do: String.trim_trailing(path, "/") <> "/#{kind}-" <> Assets.current_hash(kind)
end
