defmodule Cupel.Test.Resolver do
  @moduledoc false
  # The viewer is the map in the Plug session key "cupel_test_viewer":
  # %{"can_view" => boolean, "scopes" => :all | [binary] | anything, "raise" => true}.
  # "raise" => true makes user/1 raise; any "scopes" value is returned as is, so a test can
  # hand back one outside the contract.

  @behaviour Cupel.Resolver

  @impl Cupel.Resolver
  def user(conn) do
    case Plug.Conn.get_session(conn, "cupel_test_viewer") do
      %{"raise" => true} -> raise "resolver data source unreachable"
      viewer -> viewer
    end
  end

  @impl Cupel.Resolver
  def can_view?(%{"can_view" => can_view}), do: can_view
  def can_view?(_viewer), do: false

  @impl Cupel.Resolver
  def scopes(viewer), do: Map.get(viewer, "scopes", :all)
end
