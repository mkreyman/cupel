defmodule Cupel.Web.Assets do
  @moduledoc false

  # Serves the dashboard's CSS and JS from module attributes read at compile time, so every
  # node of the host serves them without touching the filesystem, and a host without a
  # bundler still gets a styled page. The URL carries the content hash, so the response is
  # cached forever.

  @behaviour Plug

  import Plug.Conn

  @static Path.expand("../../../priv/static", __DIR__)
  @css_path Path.join(@static, "cupel.css")
  @js_path Path.join(@static, "cupel.js")

  @external_resource @css_path
  @external_resource @js_path

  @css File.read!(@css_path)
  @js File.read!(@js_path)

  @hashes %{
    css: Base.encode16(:crypto.hash(:md5, @css), case: :lower),
    js: Base.encode16(:crypto.hash(:md5, @js), case: :lower)
  }

  @doc "The md5 of the compiled-in asset, the `:md5` segment of its URL."
  @spec current_hash(:css | :js) :: String.t()
  def current_hash(kind) when kind in [:css, :js], do: Map.fetch!(@hashes, kind)

  @impl Plug
  def init(kind) when kind in [:css, :js], do: kind

  @impl Plug
  def call(conn, :css), do: serve(conn, @css, "text/css")
  def call(conn, :js), do: serve(conn, @js, "text/javascript")

  # The host's :protect_from_forgery refuses to send JavaScript to a GET that is not an
  # XHR (Plug.CSRFProtection's cross-origin script check), which is exactly how a <script>
  # tag loads it. These are public, static bytes with no session data in them, so the
  # check has nothing to protect here; LiveDashboard's asset plug skips it the same way.
  defp serve(conn, body, content_type) do
    conn
    |> put_private(:plug_skip_csrf_protection, true)
    |> put_resp_header("content-type", content_type)
    |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
    |> send_resp(200, body)
    |> halt()
  end
end
