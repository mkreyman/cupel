defmodule Cupel.Web.Auth do
  @moduledoc false

  # The dashboard's access check and its on_mount hook. `check/2` runs once per HTTP page
  # load (from Cupel.Router.__session__/2 and Cupel.Web.Forbidden) and asks the resolver;
  # `on_mount/4` reads the decision from the signed LiveView session and either assigns
  # the viewer's scopes and the instance's config or redirects to `<path>/forbidden`.

  import Phoenix.Component, only: [assign: 2]

  alias Cupel.Config

  @type access_opts :: %{
          resolver: module() | nil,
          allow_dev: boolean(),
          env: atom(),
          path: String.t(),
          config: {module(), atom(), list()},
          live_socket_path: String.t()
        }

  @type reason :: nil | :no_resolver | :refused
  @type access :: %{required(String.t()) => boolean() | reason() | :all | [String.t()]}

  @messages %{
    no_resolver: "Cupel needs a resolver before it can show this page.",
    refused: "You do not have access to Cupel. Ask whoever runs this app to grant it."
  }

  @doc "The string the forbidden page shows for a refusal `reason`."
  @spec message(:no_resolver | :refused) :: String.t()
  def message(reason), do: Map.fetch!(@messages, reason)

  @doc "The default `:config` builder: the configuration of the instance started as `Cupel`."
  @spec default_config(map()) :: Config.t()
  def default_config(_session), do: Config.get()

  @doc """
  Asks the resolver whether the viewer of `conn` may see the dashboard. Never raises: a
  resolver that raises, exits, throws or returns a value outside its contract refuses the
  viewer and emits `[:cupel, :resolver, :error]`.
  """
  @spec check(Plug.Conn.t(), access_opts()) :: access()
  def check(_conn, %{resolver: nil, allow_dev: true, env: :dev}), do: allowed(:all)
  def check(_conn, %{resolver: nil}), do: refused(:no_resolver)

  def check(conn, %{resolver: resolver} = access) do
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
    %Config{name: name} = apply(m, f, [Plug.Conn.get_session(conn) | a])
    name
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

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
        "cupel_config" => {m, f, a},
        "cupel_live_socket_path" => socket_path
      } ->
        {:cont,
         assign(socket,
           cupel_scopes: scopes,
           cupel_config: apply(m, f, [session | a]),
           cupel_path: path,
           cupel_live_socket_path: socket_path,
           cupel_nav: nil
         )}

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
