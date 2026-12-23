defmodule Cupel.Router do
  @moduledoc """
  Mounts the Cupel dashboard (`cupel_dashboard/2`) and its MCP endpoint (`cupel_mcp/2`) in
  the host's Phoenix router.

      defmodule MyAppWeb.Router do
        use Phoenix.Router
        import Cupel.Router

        scope "/" do
          pipe_through [:browser, :require_admin]
          cupel_dashboard "/cupel", resolver: MyAppWeb.CupelResolver
        end
      end

  The dashboard runs inside the host's own pipeline, so the host's authentication applies
  first; the resolver (`Cupel.Resolver`) then decides who may view and which scopes they
  see. A viewer it refuses is redirected to `<path>/forbidden`, which answers 403.

  ## Options

    * `:resolver` - the `Cupel.Resolver` module. Without one every viewer is refused,
      except on a dev mount (`:allow_dev`).
    * `:allow_dev` - when `true` and the host router is compiled in the `:dev` Mix
      environment, a mount with no resolver lets in, with every scope, a request whose
      `Host` header and peer address (`conn.remote_ip`) are both loopback (`localhost`,
      `127.0.0.0/8`, `::1`). A request by any other host name or from any other address is
      refused, so a dev server bound to `0.0.0.0` or a staging box built in `:dev` is not
      open to other machines or to DNS rebinding. Behind a proxy the peer is the proxy, so
      a proxied dev setup needs a resolver. Ignored in every other environment. Default
      `false`.
    * `:as` - the `live_session` name, so one router can mount the dashboard twice.
      Default `:cupel_dashboard`.
    * `:on_mount` - extra `on_mount` hooks run before Cupel's own access check.
    * `:config` - `{module, function, args}` returning the `%Cupel.Config{}` the dashboard
      reads, called as `apply(module, function, [session | args])` on every mount. Default
      `{Cupel.Web.Auth, :default_config, []}`, the instance started as `Cupel`. A builder
      may return `{:error, :not_started}`; an allowed viewer then gets a 503 page saying
      Cupel is not started, never a crash.
    * `:live_socket_path` - the path of the host endpoint's LiveView socket. Default
      `"/live"`.
    * `:session_max_age` - seconds a resolver decision stays good. The resolver runs on each
      full page load and its decision is kept, with the time it was made, in the signed
      LiveView session; a reconnect, a live navigation or a patch with a session older
      than this reloads the same page in full, so the resolver decides again and a viewer
      whose access was revoked loses it within this time. A positive integer; default
      `3600`.
    * `:now` - `{module, function, args}` returning the current `DateTime`, called as
      `apply(module, function, [session | args])`; the clock `:session_max_age` is measured
      with. Default `{Cupel.Web.Auth, :now, []}`, which is `DateTime.utc_now/0`.
    * `:dashboard_repo` - an Ecto repo the dashboard reads through, such as a read replica
      of the database Cupel writes to, so the dashboard's queries never take connections
      from the host's primary pool. Deleting an example and adding a span to a dataset still
      write through the instance's own `:repo`, and the page reloaded after such a write
      reads the replica, so it can lag by the replica's delay. The host starts the repo.
      Default: the instance's `:repo`.

  A page reads the database once per page view, in the connected mount; the first (HTTP)
  render shows the page without data.

  Options are validated when the router compiles; a bad one fails the compile with an
  error naming it. `:resolver` and `:dashboard_repo` must be module names (an alias such
  as `MyApp.Repo`); `true`, `false` or a plain atom such as `:repo` is refused.
  """

  alias Cupel.Web.Auth

  @default_config {Auth, :default_config, []}
  @default_now {Auth, :now, []}
  @default_session_max_age 3600
  @known [
    :resolver,
    :allow_dev,
    :as,
    :on_mount,
    :config,
    :live_socket_path,
    :session_max_age,
    :now,
    :dashboard_repo
  ]

  @doc """
  Defines the dashboard routes under `path`: the trace list at `path`, one trace at
  `path/traces/:trace_id`, the datasets at `path/datasets` and one dataset at
  `path/datasets/:id`, the `path/forbidden` page and the asset routes, all in one
  `live_session`. See the module documentation for the options.

  The experiments screens are `path/experiments`, `path/experiments/:id` and
  `path/experiments/compare?a=:id&b=:id`.
  """
  defmacro cupel_dashboard(path, opts \\ []) do
    opts =
      if Macro.quoted_literal?(opts) do
        Macro.prewalk(opts, &expand_alias(&1, __CALLER__))
      else
        opts
      end

    env = mix_env()

    quote bind_quoted: [path: path, opts: opts, env: env] do
      full_path = Phoenix.Router.scoped_path(__MODULE__, path)

      {session_name, session_opts, route_opts, access} =
        Cupel.Router.__options__(opts, env, full_path)

      scope path, alias: false, as: false do
        import Phoenix.Router, only: [get: 4]
        import Phoenix.LiveView.Router, only: [live: 4, live_session: 3]

        live_session session_name, session_opts do
          get "/css-:md5", Cupel.Web.Assets, :css, as: :"#{session_name}_css"
          get "/js-:md5", Cupel.Web.Assets, :js, as: :"#{session_name}_js"
          get "/forbidden", Cupel.Web.Forbidden, access, as: :"#{session_name}_forbidden"
          live "/", Cupel.Web.TraceListLive, :index, route_opts
          live "/traces/:trace_id", Cupel.Web.TraceDetailLive, :show, route_opts
          live "/datasets", Cupel.Web.DatasetListLive, :index, route_opts
          live "/datasets/:id", Cupel.Web.DatasetLive, :show, route_opts
          live "/experiments", Cupel.Web.ExperimentListLive, :index, route_opts
          # Before /experiments/:id, so "compare" is never read as an id.
          live "/experiments/compare", Cupel.Web.ExperimentCompareLive, :compare, route_opts
          live "/experiments/:id", Cupel.Web.ExperimentLive, :show, route_opts
        end
      end
    end
  end

  @mcp_known [:resolver, :allow_dev, :config, :allowed_origins]

  @doc """
  Mounts Cupel's MCP endpoint at `path`, so a coding agent (Claude Code, Codex) can search
  traces, read one trace, total token use and cost, add spans to datasets and compare
  experiments:

      scope "/" do
        pipe_through [:api, :require_api_token]
        cupel_mcp "/cupel/mcp", resolver: MyAppWeb.CupelResolver
      end

  The endpoint runs inside the host's pipeline, then decides access through the resolver
  exactly as the dashboard does; options `:resolver`, `:allow_dev` and `:config` mean what
  they mean for `cupel_dashboard/2`. It answers JSON-RPC 2.0 POSTs (MCP 2025-06-18,
  Streamable HTTP without sessions) and keeps no state between requests. Connect an agent
  with `claude mcp add --transport http cupel http://127.0.0.1:4000/cupel/mcp`.

  A request with an `Origin` header is answered only when it is listed in
  `:allowed_origins`, or the request's host is loopback (`localhost`, `127.0.0.0/8`, `::1`)
  and the origin is that same host and port; any other gets HTTP 403 with
  JSON-RPC error -32001 before the resolver is asked, so a web page cannot reach the
  endpoint by DNS rebinding. A request without `Origin` (an agent, `curl`) passes.

    * `:allowed_origins` - origins (`"https://app.example.com"`, scheme, host and an
      optional port) a browser may also call the endpoint from. Default `[]`.

  The tools are `search_traces`, `get_trace`, `usage_summary`, the eval tools
  `list_datasets`, `add_span_to_dataset` (the only one that writes), `list_experiments`,
  `experiment_summary` and `compare_experiments`, and `load_guide`. A mount
  with no resolver and `allow_dev: true`, compiled in `:dev`, also offers
  `describe_tables` and `query_sql` (read-only SQL over Cupel's `cupel_*` tables with
  PostgreSQL's built-in functions; the `sql` guide lists what it refuses, and the instance
  option `:query_sql_repo` runs it as a restricted database role): every viewer
  there already sees every scope. No other mount lists them.
  """
  defmacro cupel_mcp(path, opts \\ []) do
    opts =
      if Macro.quoted_literal?(opts) do
        Macro.prewalk(opts, &expand_alias(&1, __CALLER__))
      else
        opts
      end

    env = mix_env()

    quote bind_quoted: [path: path, opts: opts, env: env] do
      full_path = Phoenix.Router.scoped_path(__MODULE__, path)
      access = Cupel.Router.__mcp_options__(opts, env, full_path)

      scope path, alias: false, as: false do
        match :*, "/", Cupel.MCP.Plug, access, as: :cupel_mcp
      end
    end
  end

  @doc false
  @spec __mcp_options__(keyword(), atom(), String.t()) :: Auth.access_opts()
  def __mcp_options__(opts, env, path) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "cupel_mcp options must be a keyword list, got: #{inspect(opts)}"
    end

    Enum.each(opts, fn {key, _} ->
      unless key in @mcp_known do
        raise ArgumentError,
              "unknown cupel_mcp option #{inspect(key)}; known options: #{inspect(@mcp_known)}"
      end
    end)

    {origins, opts} = Keyword.pop(opts, :allowed_origins, [])
    {_session, _session_opts, _route_opts, access} = __options__(opts, env, path)
    Map.put(access, :allowed_origins, allowed_origins!(origins))
  end

  # Each allowed origin as {scheme, host, port}, lower-cased, the port filled from the
  # scheme, so "https://Agent.example" and "https://agent.example:443" are one origin.
  defp allowed_origins!(origins) when is_list(origins), do: Enum.map(origins, &origin!/1)

  defp allowed_origins!(other) do
    raise ArgumentError,
          "cupel_mcp option :allowed_origins must be a list of origins such as " <>
            "\"https://app.example.com\", got: #{inspect(other)}"
  end

  defp origin!(origin) do
    case origin(origin) do
      {:ok, parsed} ->
        parsed

      :error ->
        raise ArgumentError,
              "cupel_mcp option :allowed_origins: #{inspect(origin)} is not an origin; " <>
                "write scheme://host[:port], for example \"https://app.example.com\""
    end
  end

  @doc false
  # An Origin header value (or an :allowed_origins entry) as {scheme, host, port}, or
  # :error when it is not an http(s) origin with no path, query, fragment or user info.
  @spec origin(term()) :: {:ok, Auth.origin()} | :error
  def origin(origin) when is_binary(origin) do
    with {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) <- URI.new(origin),
         scheme when scheme in ["http", "https"] <- String.downcase(scheme),
         true <- is_binary(host) and host != "",
         true <- uri.path in [nil, ""] and is_nil(uri.query) and is_nil(uri.fragment),
         true <- is_nil(uri.userinfo) do
      {:ok, {scheme, host(host), uri.port || URI.default_port(scheme)}}
    else
      _ -> :error
    end
  end

  def origin(_origin), do: :error

  @doc false
  # A host as the Origin check compares it: lower-cased, an IP address without IPv6
  # brackets and in its canonical spelling ("[0:0::1]" and "::1" are one host), so the
  # Origin's host (URI drops the brackets) and the request's (a server may keep them) match.
  @spec host(String.t()) :: String.t()
  def host(host) do
    bare = host |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]")

    case :inet.parse_strict_address(String.to_charlist(bare)) do
      {:ok, address} -> address |> :inet.ntoa() |> to_string()
      {:error, _} -> String.downcase(host)
    end
  end

  @doc false
  # Whether a host in host/1's canonical form names this machine: "localhost", 127.0.0.0/8,
  # ::1, or 127.0.0.0/8 mapped into IPv6. Used by the MCP Origin check and by allow_dev
  # (Cupel.Web.Auth), so both agree on what loopback is.
  @spec loopback?(String.t()) :: boolean()
  def loopback?("localhost"), do: true

  def loopback?(host) when is_binary(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> loopback_ip?(address)
      {:error, _} -> false
    end
  end

  @doc false
  # Whether an IP address tuple (a conn's remote_ip) is loopback, as loopback?/1.
  @spec loopback_ip?(term()) :: boolean()
  def loopback_ip?({127, _, _, _}), do: true
  def loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback_ip?({0, 0, 0, 0, 0, 0xFFFF, high, _low}), do: div(high, 256) == 127
  def loopback_ip?(_address), do: false

  # Mix.env/0 of the host router's compile, or :prod where Mix is not loaded (a release
  # compiling routes at run time). Read at macro expansion, never at run time.
  defp mix_env do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) do
      Mix.env()
    else
      :prod
    end
  end

  defp expand_alias({:__aliases__, _, _} = alias, env),
    do: Macro.expand(alias, %{env | function: {:cupel_dashboard, 2}})

  defp expand_alias(other, _env), do: other

  @doc false
  @spec __options__(keyword(), atom(), String.t()) ::
          {atom(), keyword(), keyword(), Auth.access_opts()}
  def __options__(opts, env, path \\ "/") do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "cupel_dashboard options must be a keyword list, got: #{inspect(opts)}"
    end

    Enum.each(opts, fn {key, _} ->
      unless key in @known do
        raise ArgumentError,
              "unknown cupel_dashboard option #{inspect(key)}; known options: #{inspect(@known)}"
      end
    end)

    session_name = fetch!(opts, :as, :cupel_dashboard, &is_atom/1, "an atom")
    resolver = fetch!(opts, :resolver, nil, &module_name?/1, "a module name")
    allow_dev = fetch!(opts, :allow_dev, false, &is_boolean/1, "a boolean")
    config = fetch!(opts, :config, @default_config, &mfa?/1, "a {module, function, args} tuple")
    socket = fetch!(opts, :live_socket_path, "/live", &is_binary/1, "a string")
    now = fetch!(opts, :now, @default_now, &mfa?/1, "a {module, function, args} tuple")
    dashboard_repo = fetch!(opts, :dashboard_repo, nil, &module_name?/1, "a module name")

    max_age =
      fetch!(
        opts,
        :session_max_age,
        @default_session_max_age,
        &(is_integer(&1) and &1 > 0),
        "a positive integer (seconds)"
      )

    on_mount =
      opts
      |> Keyword.get(:on_mount, [])
      |> List.wrap()

    access = %{
      resolver: resolver,
      allow_dev: allow_dev,
      env: env,
      path: path,
      config: config,
      live_socket_path: socket,
      session_max_age: max_age,
      now: now,
      dashboard_repo: dashboard_repo
    }

    session_opts = [
      session: {__MODULE__, :__session__, [access]},
      root_layout: {Cupel.Web.Layout, :root},
      layout: {Cupel.Web.Layout, :app},
      on_mount: on_mount ++ [Auth]
    ]

    {session_name, session_opts, [as: session_name], access}
  end

  defp fetch!(opts, key, default, valid?, expected) do
    value = Keyword.get(opts, key, default)

    if value == default or valid?.(value) do
      value
    else
      raise ArgumentError,
            "cupel_dashboard option #{inspect(key)} must be #{expected}, got: #{inspect(value)}"
    end
  end

  defp mfa?({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a), do: true
  defp mfa?(_), do: false

  # Hardening #12 review 7: an alias such as MyApp.Repo, not true, false or a plain atom,
  # which is_atom/1 also accepts and which would only fail on the first mount.
  defp module_name?(value) when is_atom(value),
    do: String.starts_with?(Atom.to_string(value), "Elixir.")

  defp module_name?(_), do: false

  @doc false
  # The live_session session builder, called by LiveView once per HTTP page load. It asks
  # the resolver and keeps only the decision and when it was made: the LiveView session is
  # signed, not encrypted, so the user term never goes into it. LiveView accepts a signed
  # session for days, so Cupel.Web.Auth.on_mount/4 refuses one older than
  # :session_max_age and the page reloads, asking the resolver again.
  @spec __session__(Plug.Conn.t(), Auth.access_opts()) :: map()
  def __session__(conn, access) do
    %{
      "cupel_access" => Auth.check(conn, access),
      "cupel_path" => access.path,
      "cupel_config" => access.config,
      "cupel_live_socket_path" => access.live_socket_path,
      "cupel_issued_at" => Auth.issued_at(conn, access),
      "cupel_session_max_age" => access.session_max_age,
      "cupel_now" => access.now,
      "cupel_dashboard_repo" => Map.get(access, :dashboard_repo)
    }
  end
end
