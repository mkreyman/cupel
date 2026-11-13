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

  A resolver may also define the optional `c:can_edit?/1`. Without it every viewer may
  change datasets (delete an example, add a span to a dataset, on the dashboard and over
  MCP); with it, a viewer it answers `false` for reads everything its scopes allow and
  changes nothing:

      @impl true
      def can_edit?(user), do: match?(%{role: :owner}, user)

  Cupel calls the callbacks once per full page load, inside the host's own request
  and pipeline. Only the decision (allowed or not, the scopes, and whether the viewer may
  edit) is kept in the LiveView session; the user term never leaves the request.

  The resolver fails closed: when a callback raises, exits or throws, when `can_view?/1`
  returns anything but a boolean, or when `scopes/1` returns anything but `:all` or a list
  of strings, the viewer is refused; when only `can_edit?/1` fails that way, the viewer
  keeps read access and may not edit. Either way `[:cupel, :resolver, :error]` is emitted with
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

  @doc """
  Returns `true` when `user`, already allowed by `c:can_view?/1`, may change datasets.
  Optional: a resolver without it lets every viewer edit.
  """
  @callback can_edit?(user()) :: boolean()

  @optional_callbacks can_edit?: 1
end
