defmodule Cupel.RouterTest do
  use ExUnit.Case, async: true

  import Cupel.Test.LogCapture

  alias Cupel.Router
  alias Cupel.Web.Auth

  # A config builder that always answers, so the access tests do not depend on whether an
  # instance named Cupel runs.
  @builder {Cupel.Test.DashboardConfig, :build, []}

  # TC-1.10.2
  describe "cupel_dashboard/2 routes" do
    test "each mount defines its routes in its own live_session" do
      routes = Phoenix.Router.routes(Cupel.Test.Router)

      for {mount, session} <- [{"/cupel", :cupel_dashboard}, {"/locked", :cupel_locked}] do
        paths = routes |> Enum.filter(&String.starts_with?(&1.path, mount)) |> Enum.map(& &1.path)

        for suffix <- ["", "/forbidden", "/css-:md5", "/js-:md5"] do
          assert (mount <> suffix) in paths, "#{mount}#{suffix} is not routed: #{inspect(paths)}"
        end

        live = Enum.find(routes, &(&1.path == mount and &1.plug == Phoenix.LiveView.Plug))

        assert {Cupel.Web.TraceListLive, :index, _opts, %{name: ^session} = live_session} =
                 live.metadata.phoenix_live_view

        assert live_session.extra.on_mount
               |> Enum.map(& &1.id)
               |> List.last()
               |> elem(0) == Cupel.Web.Auth
      end
    end

    test "the user's on_mount hooks run before Cupel.Web.Auth" do
      {_name, session_opts, _route, _access} =
        Router.__options__([on_mount: [SomeHook], resolver: R], :prod, "/cupel")

      assert session_opts[:on_mount] == [SomeHook, Cupel.Web.Auth]

      {_name, single, _route, _access} = Router.__options__([on_mount: SomeHook], :prod)
      assert single[:on_mount] == [SomeHook, Cupel.Web.Auth]
    end

    test ":as names the live_session, :cupel_dashboard by default" do
      assert {:cupel_dashboard, _, [as: :cupel_dashboard], _} = Router.__options__([], :prod)

      assert {:admin_cupel, _, [as: :admin_cupel], _} =
               Router.__options__([as: :admin_cupel], :prod)
    end
  end

  # TC-1.10.5
  describe "__options__/2 and allow_dev" do
    test "allow_dev lets a mount with no resolver through only in :dev, with every scope" do
      assert %{"allowed" => true, "scopes" => :all, "reason" => nil} =
               check([allow_dev: true], :dev)

      for env <- [:test, :prod] do
        assert %{"allowed" => false, "reason" => :no_resolver, "scopes" => []} =
                 check([allow_dev: true], env)
      end

      assert %{"allowed" => false, "reason" => :no_resolver} = check([allow_dev: false], :dev)
      assert %{"allowed" => false, "reason" => :no_resolver} = check([], :dev)
    end

    # Hardening #11 item 19: a dev build reachable from elsewhere (a server bound to 0.0.0.0
    # in Docker, a staging box built in :dev) must not let everyone in. allow_dev applies
    # only when the request's Host and its peer address are both loopback.
    test "allow_dev lets in only a request whose host and peer are loopback" do
      for host <- ["localhost", "LOCALHOST", "127.0.0.1", "127.8.9.10", "::1", "[::1]"],
          ip <- [{127, 0, 0, 1}, {127, 1, 2, 3}, {0, 0, 0, 0, 0, 0, 0, 1}] do
        assert %{"allowed" => true, "scopes" => :all} =
                 check([allow_dev: true], :dev, conn(host, ip)),
               "#{host} from #{inspect(ip)}"
      end

      # A loopback peer on a dual-stack socket, as IPv4 mapped into IPv6.
      assert %{"allowed" => true} =
               check(
                 [allow_dev: true],
                 :dev,
                 conn("localhost", {0, 0, 0, 0, 0, 65_535, 32_512, 1})
               )

      for {host, ip} <- [
            # A server bound to 0.0.0.0, reached by its LAN address or name.
            {"192.168.1.20", {192, 168, 1, 7}},
            {"devbox.local", {127, 0, 0, 1}},
            {"0.0.0.0", {127, 0, 0, 1}},
            # DNS rebinding: a loopback peer, but the browser sends the attacker's host.
            {"evil.example", {127, 0, 0, 1}},
            # A loopback Host header sent from another machine.
            {"localhost", {10, 0, 0, 5}},
            {"127.0.0.1", {0, 0, 0, 0, 0, 65_535, 2_560, 5}},
            {"localhost", {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}}
          ] do
        assert %{"allowed" => false, "reason" => :no_resolver, "scopes" => []} =
                 check([allow_dev: true], :dev, conn(host, ip)),
               "#{host} from #{inspect(ip)}"
      end
    end

    test "the session builder carries the decision, the mount path and the config builder" do
      {_name, session_opts, _route, _access} =
        Router.__options__(
          [allow_dev: true, live_socket_path: "/socket", config: @builder],
          :dev,
          "/admin/cupel"
        )

      {Router, :__session__, args} = session_opts[:session]

      session = apply(Router, :__session__, [conn("localhost", {127, 0, 0, 1}) | args])
      # G27: the decision carries when it was made, the max age and the clock.
      {issued_at, session} = Map.pop!(session, "cupel_issued_at")
      assert_in_delta issued_at, System.os_time(:second), 5

      assert session == %{
               "cupel_access" => %{
                 "allowed" => true,
                 "reason" => nil,
                 "scopes" => :all,
                 "can_edit" => true
               },
               "cupel_path" => "/admin/cupel",
               "cupel_config" => @builder,
               "cupel_live_socket_path" => "/socket",
               "cupel_session_max_age" => 3600,
               "cupel_now" => {Cupel.Web.Auth, :now, []},
               "cupel_dashboard_repo" => nil
             }
    end
  end

  describe "option validation at compile time" do
    test "an unknown option is named" do
      assert_raise ArgumentError, ~r/unknown cupel_dashboard option :resolvr/, fn ->
        Router.__options__([resolvr: R], :prod)
      end
    end

    test "a value of the wrong type is named" do
      assert_raise ArgumentError, ~r/option :allow_dev must be a boolean, got: "yes"/, fn ->
        Router.__options__([allow_dev: "yes"], :prod)
      end

      assert_raise ArgumentError, ~r/option :config must be a \{module, function, args\}/, fn ->
        Router.__options__([config: &Function.identity/1], :prod)
      end

      assert_raise ArgumentError, ~r/option :resolver must be a module/, fn ->
        Router.__options__([resolver: "R"], :prod)
      end

      # Hardening #12 review 7: a boolean or plain atom is not a module name.
      for bad <- [true, false, :resolver] do
        assert_raise ArgumentError, ~r/option :resolver must be a module name/, fn ->
          Router.__options__([resolver: bad], :prod)
        end
      end

      assert_raise ArgumentError, ~r/options must be a keyword list/, fn ->
        Router.__options__([:resolver], :prod)
      end
    end

    test "a router with a bad option fails to compile, naming the option" do
      code = """
      defmodule Cupel.RouterTest.BadRouter do
        use Phoenix.Router
        import Cupel.Router
        cupel_dashboard "/cupel", resolver: Cupel.Test.Resolver, as: "nope"
      end
      """

      assert_raise ArgumentError, ~r/option :as must be an atom/, fn ->
        Code.compile_string(code)
      end
    end
  end

  describe "dashboard config keys" do
    test "default to a 5 s query timeout and Cupel.Store, and are validated" do
      config = Cupel.Config.validate!(repo: Cupel.Test.Repo)
      assert config.dashboard_query_timeout == 5_000
      assert config.dashboard_store == Cupel.Store

      assert_raise ArgumentError, ~r/:dashboard_query_timeout must be a positive integer/, fn ->
        Cupel.Config.validate!(repo: Cupel.Test.Repo, dashboard_query_timeout: 0)
      end

      assert_raise ArgumentError, ~r/:dashboard_store must be a module/, fn ->
        Cupel.Config.validate!(repo: Cupel.Test.Repo, dashboard_store: "Store")
      end
    end

    test "the default :config builder never raises: an unstarted instance is an error value" do
      assert Auth.default_config(%{"any" => "session"}, :cupel_router_test_never_started) ==
               {:error, :not_started}

      name = Cupel.DataCase.unique_name()

      capture_log(fn ->
        start_supervised!({Cupel, repo: Cupel.Test.Repo, name: name})
      end)

      assert %Cupel.Config{name: ^name} = Auth.default_config(%{}, name)

      assert {:ok, %Cupel.Config{name: ^name}} =
               Auth.build_config({Auth, :default_config, [name]}, %{})
    end

    test "a builder returning anything else is a host bug, named" do
      assert_raise ArgumentError, ~r/:config builder .* must return a %Cupel.Config\{\}/, fn ->
        Auth.build_config({Map, :get, [:missing]}, %{})
      end
    end

    test "allow_dev on a mount whose instance is not started shows the not-started page" do
      {_name, _session_opts, _route, access} =
        Router.__options__(
          [allow_dev: true, config: {Auth, :default_config, [:cupel_router_test_never_started]}],
          :dev,
          "/cupel"
        )

      assert %{"allowed" => false, "reason" => :not_started} =
               Auth.check(conn("localhost", {127, 0, 0, 1}), access)
    end
  end

  defp check(opts, env, conn \\ conn("localhost", {127, 0, 0, 1})) do
    {_name, _session_opts, _route, access} =
      Router.__options__(Keyword.put(opts, :config, @builder), env, "/cupel")

    Auth.check(conn, access)
  end

  defp conn(host, remote_ip),
    do: %{Phoenix.ConnTest.build_conn() | host: host, remote_ip: remote_ip}
end
