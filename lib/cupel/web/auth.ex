defmodule Cupel.Web.Auth do
  @moduledoc false

  # The dashboard's access check and its on_mount hook. `check/2` runs once per HTTP page
  # load (from Cupel.Router.__session__/2 and Cupel.Web.Forbidden) and asks the resolver;
  # `on_mount/4` reads the decision from the signed LiveView session and either assigns
  # the viewer's scopes and the instance's config or redirects to `<path>/forbidden`.

  import Phoenix.Component, only: [assign: 2]

  alias Cupel.Config

  # :allowed_origins is cupel_mcp's only (G7): the origins a browser may call it from.
  @type access_opts :: %{
          optional(:allowed_origins) => [origin()],
          required(:resolver) => module() | nil,
          required(:allow_dev) => boolean(),
          required(:env) => atom(),
          required(:path) => String.t(),
          required(:config) => {module(), atom(), list()},
          required(:live_socket_path) => String.t()
        }

  @typedoc "An origin as `{scheme, host, port}`, lower-cased (`Cupel.Router.origin/1`)."
  @type origin :: {String.t(), String.t(), :inet.port_number()}

  @type reason :: nil | :no_resolver | :refused | :not_started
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

  defp decide(_conn, %{resolver: nil, allow_dev: true, env: :dev}), do: allowed(:all)
  defp decide(_conn, %{resolver: nil}), do: refused(:no_resolver)

  defp decide(conn, %{resolver: resolver} = access) do
    with {:ok, user} <- invoke(:user, fn -> resolver.user(conn) end),
         {:ok, true} <- invoke(:can_view?, fn -> resolver.can_view?(user) end, &boolean/1),
         {:ok, scopes} <- invoke(:scopes, fn -> resolver.scopes(user) end, &scopes/1) do
      allowed(scopes)
    else
      {:ok, false} ->
        refused(:refused)

      {:error, callback, reason} ->
        emit_error(conn, access, callback, reason)
        refused(:refused)
    end
  end

  defp allowed(scopes), do: %{"allowed" => true, "reason" => nil, "scopes" => scopes}
  defp refused(reason), do: %{"allowed" => false, "reason" => reason, "scopes" => []}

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
      reason: inspect(reason)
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

  @doc """
  The `on_mount` hook every dashboard LiveView runs last. Assigns `@cupel_scopes`,
  `@cupel_config`, `@cupel_path` and `@cupel_live_socket_path` for an allowed viewer;
  redirects anyone else to `<path>/forbidden`.
  """
  @spec on_mount(:default, map() | :not_mounted_at_router, map(), Phoenix.LiveView.Socket.t()) ::
          {:cont | :halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, session, socket) do
    case session do
      %{
        "cupel_access" => %{"allowed" => true, "scopes" => scopes},
        "cupel_path" => path,
        "cupel_config" => mfa,
        "cupel_live_socket_path" => socket_path
      } ->
        # The instance may have stopped since the page load decided access (the connected
        # mount, a live navigation), so the builder's answer is checked again here.
        case build_config(mfa, session) do
          {:ok, config} ->
            {:cont,
             assign(socket,
               cupel_scopes: scopes,
               cupel_config: config,
               cupel_path: path,
               cupel_live_socket_path: socket_path,
               cupel_nav: nil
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

  @doc "The forbidden page's path under the mount `path`."
  @spec forbidden_path(String.t()) :: String.t()
  def forbidden_path(path), do: String.trim_trailing(path, "/") <> "/forbidden"
end
