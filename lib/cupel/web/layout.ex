defmodule Cupel.Web.Layout do
  @moduledoc false

  # The dashboard's layouts. `root/1` is the HTML document, linking the shipped assets;
  # `app/1` is the LiveView layout with the header, the navigation, the flash blocks and
  # `main#cupel-main`. The navigation lives in `app/1` so `aria-current` follows live
  # navigation. A screen marks its link by assigning `@cupel_nav` to the item's key.

  use Phoenix.Component

  alias Cupel.Web.Assets

  @doc """
  The navigation items: `{label, path under the mount, key}`. The link's id is
  `cupel-nav-<key>`.
  """
  @spec nav_items() :: [{String.t(), String.t(), atom()}]
  def nav_items do
    [
      {"Traces", "/", :traces},
      {"Datasets", "/datasets", :datasets},
      {"Experiments", "/experiments", :experiments}
    ]
  end

  @doc "The URL of a navigation `path` under the mount `base`."
  @spec nav_href(String.t(), String.t()) :: String.t()
  def nav_href(base, "/"), do: base
  def nav_href(base, path), do: String.trim_trailing(base, "/") <> path

  @doc "The URL of the compiled-in asset `kind` under the mount `base`."
  @spec asset_path(String.t(), :css | :js) :: String.t()
  def asset_path(base, kind),
    do: String.trim_trailing(base, "/") <> "/#{kind}-" <> Assets.current_hash(kind)

  @doc "The root layout."
  @spec root(map()) :: Phoenix.LiveView.Rendered.t()
  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" phx-socket={@cupel_live_socket_path}>
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Phoenix.Controller.get_csrf_token()} />
        <title>{page_title(assigns)}</title>
        <link rel="stylesheet" href={asset_path(@cupel_path, :css)} />
        <script defer src={asset_path(@cupel_path, :js)}>
        </script>
      </head>
      <body class="cupel">
        {@inner_content}
      </body>
    </html>
    """
  end

  @doc "The LiveView layout: header, navigation, flash and the main element."
  @spec app(map()) :: Phoenix.LiveView.Rendered.t()
  def app(assigns) do
    ~H"""
    <header class="cupel-header">
      <.link navigate={@cupel_path} class="cupel-brand">Cupel</.link>
      <nav id="cupel-nav" aria-label="Cupel">
        <.link
          :for={{label, path, key} <- nav_items()}
          id={"cupel-nav-#{key}"}
          navigate={nav_href(@cupel_path, path)}
          class="cupel-nav-link"
          aria-current={if @cupel_nav == key, do: "page"}
        >
          {label}
        </.link>
      </nav>
    </header>
    <main id="cupel-main">
      <div
        :if={info = Phoenix.Flash.get(@flash, :info)}
        id="flash-info"
        class="cupel-flash"
        role="status"
        phx-click={Phoenix.LiveView.JS.push("lv:clear-flash", value: %{key: "info"})}
      >
        {info}
      </div>
      <div
        :if={error = Phoenix.Flash.get(@flash, :error)}
        id="flash-error"
        class="cupel-flash"
        role="alert"
        phx-click={Phoenix.LiveView.JS.push("lv:clear-flash", value: %{key: "error"})}
      >
        {error}
      </div>
      {@inner_content}
    </main>
    """
  end

  defp page_title(%{page_title: title}) when is_binary(title), do: title <> " · Cupel"
  defp page_title(_assigns), do: "Cupel"
end
