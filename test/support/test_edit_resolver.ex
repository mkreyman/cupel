defmodule Cupel.Test.EditResolver do
  @moduledoc false
  # Cupel.Test.Resolver plus the optional can_edit?/1 (hardening #11 item 22): the viewer
  # map's "can_edit" value is returned as is, so a test can hand back a non-boolean, and
  # "edit_raise" => true makes it raise.

  @behaviour Cupel.Resolver

  alias Cupel.Test.Resolver

  @impl Cupel.Resolver
  defdelegate user(conn), to: Resolver

  @impl Cupel.Resolver
  defdelegate can_view?(viewer), to: Resolver

  @impl Cupel.Resolver
  defdelegate scopes(viewer), to: Resolver

  @impl Cupel.Resolver
  def can_edit?(%{"edit_raise" => true}), do: raise("edit permission source unreachable")
  def can_edit?(viewer), do: Map.get(viewer, "can_edit", false)
end
