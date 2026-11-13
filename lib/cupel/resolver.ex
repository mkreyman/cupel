defmodule Cupel.Resolver do
  @moduledoc """
  Decides who may see the Cupel dashboard, and which scopes each viewer sees.

  The host writes one module and passes it to the router macro:

      defmodule MyAppWeb.CupelResolver do
        @behaviour Cupel.Resolver

        @impl true
        def user(conn), do: conn.assigns[:current_user]

        @impl true
        def can_view?(user), do: match?(%{admin?: true}, user)

        @impl true
        def scopes(%{org_id: org_id}), do: [to_string(org_id)]
        def scopes(_user), do: []
      end

      cupel_dashboard "/cupel", resolver: MyAppWeb.CupelResolver

  Cupel calls the three callbacks once per full page load, inside the host's own request
  and pipeline. Only the decision (allowed or not, and the scopes) is kept in the
  LiveView session; the user term never leaves the request.

  The resolver fails closed: when a callback raises, exits or throws, when `can_view?/1`
  returns anything but a boolean, or when `scopes/1` returns anything but `:all` or a list
  of strings, the viewer is refused and `[:cupel, :resolver, :error]` is emitted with
  measurements `%{count: 1}` and metadata `%{name: instance, resolver: module, callback:
  callback, reason: inspected_reason}`. Nothing is logged.
  """

  @typedoc "Whatever the host uses to identify a viewer; Cupel never inspects it."
  @type user :: term()

  @doc "Returns the viewer of `conn`, read from the host's own session or assigns."
  @callback user(Plug.Conn.t()) :: user()

  @doc "Returns `true` when `user` may see the dashboard."
  @callback can_view?(user()) :: boolean()

  @doc """
  Returns the scopes `user` sees: `:all`, or a list of scope strings (the `scope` a span was
  recorded with). An empty list shows nothing.
  """
  @callback scopes(user()) :: :all | [String.t()]
end
