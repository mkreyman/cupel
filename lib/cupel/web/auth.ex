defmodule Cupel.Web.Auth do
  @moduledoc false

  # The dashboard's access check and its on_mount hook. `check/2` runs once per HTTP page
  # load (from Cupel.Router.__session__/2 and Cupel.Web.Forbidden) and asks the resolver;
  # `on_mount/4` reads the decision from the signed LiveView session and either assigns
  # the viewer's scopes and the instance's config or redirects to `<path>/forbidden`.
  #
  # The decision carries the time it was made ("cupel_issued_at", from the mount's `:now`
  # clock). LiveView accepts a signed session for 14 days, so without this a viewer the
  # resolver no longer allows would keep access through reconnects and live navigation
  # until a full reload (G27). A session older than "cupel_session_max_age" seconds mounts
  # with no scopes, so the view loads nothing, and a handle_params hook redirects it to
  # the URL it asked for with a full page load, where the resolver decides again. The same
  # hook checks the age on every later patch, and a handle_event hook halts every event of
  # an expired session before the view's handler runs, so a page left open writes nothing;
  # a handle_info hook does the same for messages, so a live refresh stops reading too.

  import Phoenix.Component, only: [assign: 2]

  alias Cupel.Config

  # :allowed_origins is cupel_mcp's only (G7): the origins a browser may call it from.
  @type access_opts :: %{
          optional(:allowed_origins) => [origin()],
          optional(:dashboard_repo) => module() | nil,
          required(:resolver) => module() | nil,
          required(:allow_dev) => boolean(),
          required(:env) => atom(),
          required(:path) => String.t(),
          required(:config) => {module(), atom(), list()},
          required(:live_socket_path) => String.t(),
          required(:session_max_age) => pos_integer(),
          required(:now) => {module(), atom(), list()}
        }

  @typedoc "An origin as `{scheme, host, port}`, lower-cased (`Cupel.Router.origin/1`)."
  @type origin :: {String.t(), String.t(), :inet.port_number()}

  @type reason :: nil | :no_resolver | :refused | :not_started

  # Seconds a session's issue time may be ahead of this node's clock and still be fresh.
  @max_clock_skew 300
  @type access :: %{required(String.t()) => boolean() | reason() | :all | [String.t()]}

  @messages %{
    no_resolver: "Cupel needs a resolver before it can show this page.",
    refused: "You do not have access to Cupel. Ask whoever runs this app to grant it.",
    not_started:
      "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."
  }

  @doc "The string the forbidden page shows for a refusal `reason`."
  @spec message(:no_resolver | :refused | :not_started) :: String.t()
  def message(reason), do: Map.fetch!(@messages, reason)

  @doc """
  The string shown, on the dashboard and as the MCP tool error, to a viewer who may read but
  not change datasets (`c:Cupel.Resolver.can_edit?/1` answered `false`).
  """
  @spec read_only_message() :: String.t()
  def read_only_message, do: "Your access to Cupel lets you view datasets but not change them."

  @doc """
  The default `:config` builder: the configuration of the instance started as `name`
  (default `Cupel`), or `{:error, :not_started}` when no such instance runs. Never raises.
  """
  @spec default_config(map(), atom()) :: Config.t() | {:error, :not_started}
  def default_config(_session, name \\ Cupel) do
    case Config.fetch(name) do
      {:ok, config} -> config
      :error -> {:error, :not_started}
    end
  end

  @doc """
  Applies the mount's `:config` builder to `session`. A builder may answer
  `{:error, :not_started}`; any other value that is not a `%Cupel.Config{}` raises
  `ArgumentError` naming the builder, since that is a bug in the host's builder.
  """
  @spec build_config({module(), atom(), list()}, map()) ::
          {:ok, Config.t()} | {:error, :not_started}
  def build_config({m, f, a}, session) do
    case apply(m, f, [session | a]) do
      %Config{} = config ->
        {:ok, config}

      {:error, :not_started} ->
        {:error, :not_started}

      other ->
        raise ArgumentError,
              "the cupel_dashboard :config builder #{inspect({m, f, a})} must return a " <>
                "%Cupel.Config{} or {:error, :not_started}, got: #{inspect(other)}"
    end
  end

  @doc """
  Asks the resolver whether the viewer of `conn` may see the dashboard. Never raises: a
  resolver that raises, exits, throws or returns a value outside its contract refuses the
  viewer and emits `[:cupel, :resolver, :error]`.
  """
  @spec check(Plug.Conn.t(), access_opts()) :: access()
  def check(conn, access) do
    case decide(conn, access) do
      %{"allowed" => true} = decision -> require_instance(decision, conn, access)
      refusal -> refusal
    end
  end

  # An allowed viewer of a mount whose Cupel instance is not running gets the not-started
  # page instead of a crash in on_mount. Refused viewers are never told about the instance.
  defp require_instance(decision, conn, %{config: mfa}) do
    case build_config(mfa, session(conn)) do
      {:ok, _config} -> decision
      {:error, :not_started} -> refused(:not_started)
    end
  end

  # allow_dev lets everyone in with every scope, so it applies only to a request from this
  # machine to this machine (hardening #11 item 19): the Host header and the peer address
  # are both loopback. A dev server bound to 0.0.0.0 (Docker) or a staging box built in
  # :dev is reached by another host name or from another address and is refused; a DNS
  # rebinding page sends its own name as Host. Behind a proxy the peer is the proxy, so a
  # proxied dev setup needs a resolver.
  defp decide(conn, %{resolver: nil, allow_dev: true, env: :dev}) do
    if local_request?(conn), do: allowed(:all, true), else: refused(:no_resolver)
  end

  defp decide(_conn, %{resolver: nil}), do: refused(:no_resolver)

  defp decide(conn, %{resolver: resolver} = access) do
    with {:ok, user} <- invoke(:user, fn -> resolver.user(conn) end),
         {:ok, true} <- invoke(:can_view?, fn -> resolver.can_view?(user) end, &boolean/1),
         {:ok, scopes} <- invoke(:scopes, fn -> resolver.scopes(user) end, &scopes/1) do
      allowed(scopes, can_edit?(conn, access, user))
    else
      {:ok, false} ->
        refused(:refused)

      {:error, callback, reason} ->
        emit_error(conn, access, callback, reason)
        refused(:refused)
    end
  end

  # Who may change datasets (hardening #11 item 22). A resolver without the optional
  # can_edit?/1 lets every viewer edit, as before; one with it is asked only after the
  # viewer is allowed in. A can_edit?/1 that fails denies edit alone, with telemetry: the
  # viewer keeps read access.
  defp can_edit?(conn, %{resolver: resolver} = access, user) do
    with true <- Code.ensure_loaded?(resolver) and function_exported?(resolver, :can_edit?, 1),
         {:error, callback, reason} <-
           invoke(:can_edit?, fn -> resolver.can_edit?(user) end, &boolean/1) do
      emit_error(conn, access, callback, reason)
      false
    else
      false -> true
      {:ok, can_edit?} -> can_edit?
    end
  end

  defp local_request?(%Plug.Conn{host: host, remote_ip: remote_ip}) when is_binary(host),
    do: Cupel.Router.loopback?(Cupel.Router.host(host)) and Cupel.Router.loopback_ip?(remote_ip)

  defp local_request?(_conn), do: false

  defp allowed(scopes, can_edit?),
    do: %{"allowed" => true, "reason" => nil, "scopes" => scopes, "can_edit" => can_edit?}

  defp refused(reason),
    do: %{"allowed" => false, "reason" => reason, "scopes" => [], "can_edit" => false}

  defp invoke(callback, fun, validate \\ &{:ok, &1}) do
    case validate.(fun.()) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, callback, reason}
    end
  rescue
    exception -> {:error, callback, exception}
  catch
    kind, reason -> {:error, callback, {kind, reason}}
  end

  defp boolean(value) when is_boolean(value), do: {:ok, value}
  defp boolean(value), do: {:error, {:not_a_boolean, value}}

  defp scopes(:all), do: {:ok, :all}

  defp scopes(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: {:error, {:invalid_scopes, list}}
  end

  defp scopes(other), do: {:error, {:invalid_scopes, other}}

  defp emit_error(conn, access, callback, reason) do
    :telemetry.execute([:cupel, :resolver, :error], %{count: 1}, %{
      name: instance_name(conn, access),
      resolver: access.resolver,
      callback: callback,
      reason: Cupel.InternalError.describe(reason)
    })
  end

  # The instance the mount reads, from the same :config builder on_mount uses. A builder
  # that fails here leaves the name nil rather than turning a refusal into a 500.
  defp instance_name(conn, %{config: {m, f, a}}) do
    {:ok, %Config{name: name}} = build_config({m, f, a}, session(conn))
    name
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # The Plug session, or an empty map when the host's pipeline never fetched it.
  defp session(conn), do: Map.get(conn.private, :plug_session, %{})

  @doc "The default `:now` clock of a dashboard mount: `DateTime.utc_now/0`."
  @spec now(map()) :: DateTime.t()
  def now(_session), do: DateTime.utc_now()

  @doc "When the page load of `conn` decided access, in Unix seconds of the mount's clock."
  @spec issued_at(Plug.Conn.t(), access_opts()) :: integer()
  def issued_at(conn, %{now: mfa}), do: unix_now(mfa, session(conn))

  @doc """
  Whether the access decision in a LiveView `session` is younger than its max age. A
  session without an issue time, a max age or a clock (signed before they existed) is not.
  A decision from a clock up to 300 s ahead of this node's counts as fresh, so nodes whose
  clocks differ by a little never reload each other's sessions in a loop; one further
  ahead does not, so a node whose clock runs hours fast cannot mint a session that stays
  fresh for those hours plus the max age (hardening #11 item 24).
  """
  @spec fresh?(map()) :: boolean()
  def fresh?(
        %{
          "cupel_issued_at" => issued_at,
          "cupel_session_max_age" => max_age,
          "cupel_now" => {_, _, _} = mfa
        } = session
      )
      when is_integer(issued_at) and is_integer(max_age) do
    age = unix_now(mfa, session) - issued_at
    age <= max_age and -age <= @max_clock_skew
  end

  def fresh?(_session), do: false

  defp unix_now({m, f, a}, session), do: m |> apply(f, [session | a]) |> DateTime.to_unix()

  @doc """
  The `on_mount` hook every dashboard LiveView runs last. Assigns `@cupel_scopes`,
  `@cupel_can_edit`, `@cupel_config` (reads), `@cupel_write_config` (writes), `@cupel_path` and `@cupel_live_socket_path` for an allowed viewer;
  redirects anyone else to `<path>/forbidden`. A session older than its max age mounts
  with no scopes and is redirected to its own URL with a full page load (see above).
  """
  @spec on_mount(:default, map() | :not_mounted_at_router, map(), Phoenix.LiveView.Socket.t()) ::
          {:cont | :halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, session, socket) do
    case session do
      %{
        "cupel_access" => %{"allowed" => true, "scopes" => scopes} = access,
        "cupel_path" => path,
        "cupel_config" => mfa,
        "cupel_live_socket_path" => socket_path
      } ->
        # The instance may have stopped since the page load decided access (the connected
        # mount, a live navigation), so the builder's answer is checked again here.
        case build_config(mfa, session) do
          {:ok, config} ->
            expired? = not fresh?(session)

            {:cont,
             socket
             |> assign(
               cupel_scopes: if(expired?, do: [], else: scopes),
               # A session signed before can_edit existed carries none, and is read-only
               # until its next page load decides again.
               cupel_can_edit: not expired? and Map.get(access, "can_edit") == true,
               cupel_session_expired: expired?,
               cupel_config: read_config(config, session),
               cupel_write_config: config,
               cupel_path: path,
               cupel_live_socket_path: socket_path,
               cupel_nav: nil
             )
             |> Phoenix.LiveView.attach_hook(
               :cupel_session_age,
               :handle_params,
               &reload_expired(&1, &2, &3, session)
             )
             |> Phoenix.LiveView.attach_hook(
               :cupel_dead_render,
               :handle_params,
               &skip_dead_render/3
             )
             |> Phoenix.LiveView.attach_hook(
               :cupel_session_age_events,
               :handle_event,
               &refuse_expired_event(&1, &2, &3, session)
             )
             |> Phoenix.LiveView.attach_hook(
               :cupel_session_age_info,
               :handle_info,
               &refuse_expired_info(&1, &2, session)
             )}

          {:error, :not_started} ->
            {:halt, Phoenix.LiveView.redirect(socket, to: forbidden_path(path))}
        end

      %{"cupel_path" => path} ->
        {:halt, Phoenix.LiveView.redirect(socket, to: forbidden_path(path))}

      _ ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/")}
    end
  end

  # Reads go through the mount's dashboard_repo when it has one (hardening #11 item 21); the
  # two dashboard writes use @cupel_write_config, the instance's own repo.
  defp read_config(config, %{"cupel_dashboard_repo" => repo}) when is_atom(repo) and repo != nil,
    do: %{config | repo: repo}

  defp read_config(config, _session), do: config

  # The second handle_params hook (hardening #11 item 21): the dead (HTTP) render of a page
  # reads nothing; it stops before the view's own handle_params, so the page renders its
  # mount state and the connected mount, which follows at once, does the one read. The
  # session-age hook above it still runs first, so an expired session reloads either way.
  defp skip_dead_render(_params, _uri, socket) do
    if Phoenix.LiveView.connected?(socket), do: {:cont, socket}, else: {:halt, socket}
  end

  # The handle_params hook: a session that was expired at mount, or has expired since,
  # reloads the URL it is on with a full page load (redirect/2, not navigate), which runs
  # the host's pipeline and the resolver again.
  # It also keeps the URL the view is on, which the handle_event hook reloads.
  defp reload_expired(_params, uri, socket, session) do
    path = local_path(uri)

    if socket.assigns.cupel_session_expired or not fresh?(session) do
      {:halt, Phoenix.LiveView.redirect(socket, to: path)}
    else
      {:cont, assign(socket, cupel_url: path)}
    end
  end

  # The handle_event hook: an event from a page left open past the max age (Add to
  # dataset, delete example, or any other) is halted before the view's handler runs, so
  # nothing is written, and the page reloads in full as above. handle_params always runs
  # before the first event, so @cupel_url is set; the mount path is the fallback.
  defp refuse_expired_event(_event, _params, socket, session), do: refuse_expired(socket, session)

  # The handle_info hook: a message to the view (the experiment page's :refresh tick, which
  # re-reads results with no event) is a read path too, so an expired session reloads
  # instead of loading new rows.
  defp refuse_expired_info(_message, socket, session), do: refuse_expired(socket, session)

  defp refuse_expired(socket, session) do
    if socket.assigns.cupel_session_expired or not fresh?(session) do
      to = Map.get(socket.assigns, :cupel_url) || socket.assigns.cupel_path
      {:halt, Phoenix.LiveView.redirect(socket, to: to)}
    else
      {:cont, socket}
    end
  end

  defp local_path(uri) do
    case URI.parse(uri) do
      %URI{path: path, query: nil} -> path || "/"
      %URI{path: path, query: query} -> (path || "/") <> "?" <> query
    end
  end

  @doc "The forbidden page's path under the mount `path`."
  @spec forbidden_path(String.t()) :: String.t()
  def forbidden_path(path), do: String.trim_trailing(path, "/") <> "/forbidden"
end
