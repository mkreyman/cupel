defmodule Cupel.Web.TraceListLive do
  @moduledoc false

  # The trace list at the mount root. US-1.10 ships the shell; US-1.11 fills it.

  use Phoenix.LiveView

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Traces", cupel_nav: :traces)}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <h1 id="cupel-page-title">Traces</h1>
    """
  end
end
