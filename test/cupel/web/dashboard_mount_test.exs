defmodule Cupel.Web.DashboardMountTest do
  use Cupel.ConnCase, async: true

  import Cupel.Test.LogCapture

  alias Cupel.Web.{Assets, Auth}

  @refused "You do not have access to Cupel. Ask whoever runs this app to grant it."
  @no_resolver "Cupel needs a resolver before it can show this page."

  # TC-1.10.3
  describe "an allowed viewer" do
    test "sees the layout, with the resolver's scopes and the injected config", %{conn: conn} do
      conn =
        viewer_conn(conn, %{"can_view" => true, "scopes" => ["acme"]}, %{
          dashboard_query_timeout: 4321
        })

      {:ok, view, html} = live(conn, "/cupel")

      assert has_element?(view, "#cupel-nav #cupel-nav-traces[aria-current=page]")
      assert has_element?(view, "#cupel-nav-traces[href='/cupel']")
      assert has_element?(view, "main#cupel-main h1#cupel-page-title", "Traces")

      # The disconnected render carries the root layout and its asset links.
      assert html =~ ~s(href="/cupel/css-#{Assets.current_hash(:css)}")
      assert html =~ ~s(src="/cupel/js-#{Assets.current_hash(:js)}")
      assert html =~ ~s(phx-socket="/live")

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.cupel_scopes == ["acme"]
      # 4321 can only come from Cupel.Test.DashboardConfig's override (default 5_000).
      assert assigns.cupel_config.dashboard_query_timeout == 4321
      assert assigns.cupel_config.repo == Cupel.Test.Repo
      assert assigns.cupel_path == "/cupel"
    end

    test "with scopes :all", %{conn: conn} do
      conn = viewer_conn(conn, %{"can_view" => true, "scopes" => :all})
      {:ok, view, _html} = live(conn, "/cupel")
      assert :sys.get_state(view.pid).socket.assigns.cupel_scopes == :all
    end

    test "an empty scope list is a valid answer, not an error", %{conn: conn} do
      conn = viewer_conn(conn, %{"can_view" => true, "scopes" => []})
      {:ok, view, _html} = live(conn, "/cupel")
      assert :sys.get_state(view.pid).socket.assigns.cupel_scopes == []
    end

    test "is sent from the forbidden page back to the mount root", %{conn: conn} do
      conn = conn |> viewer_conn(%{"can_view" => true}) |> get("/cupel/forbidden")
      assert redirected_to(conn, 302) == "/cupel"
    end
  end

  # TC-1.10.4
  describe "refusals" do
    test "a viewer the resolver refuses gets 403 with the access string", %{conn: conn} do
      conn = viewer_conn(conn, %{"can_view" => false})

      assert {:error, {:redirect, %{to: "/cupel/forbidden"}}} = live(conn, "/cupel")

      forbidden = get(conn, "/cupel/forbidden")
      assert forbidden.status == 403
      assert forbidden_text(forbidden) == @refused
    end

    test "a mount with no resolver gets 403 with the no-resolver string", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/locked/forbidden"}}} = live(conn, "/locked")

      forbidden = get(build_conn(), "/locked/forbidden")
      assert forbidden.status == 403
      assert forbidden_text(forbidden) == @no_resolver
    end

    test "access is decided per page load", %{conn: conn} do
      refused = viewer_conn(conn, %{"can_view" => false})
      assert {:error, {:redirect, %{to: "/cupel/forbidden"}}} = live(refused, "/cupel")

      # The same session, flipped: the next page load asks the resolver again.
      allowed = viewer_conn(refused, %{"can_view" => true})
      assert get_session(allowed, "cupel_test_viewer") == %{"can_view" => true}
      assert {:ok, _view, _html} = live(allowed, "/cupel")
    end

    test "a session with no viewer is refused", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/cupel/forbidden"}}} =
               conn |> init_test_session(%{}) |> live("/cupel")
    end
  end

  # Design principle 6: a mount whose Cupel instance is not started never answers 500.
  describe "an unstarted Cupel instance" do
    @not_started "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."

    test "an allowed viewer gets 503 with the not-started string", %{conn: conn} do
      conn = viewer_conn(conn, %{"can_view" => true})

      assert {:error, {:redirect, %{to: "/unstarted/forbidden"}}} = live(conn, "/unstarted")

      page = get(conn, "/unstarted/forbidden")
      assert page.status == 503
      assert page |> html_response(503) |> text_of("#cupel-forbidden") == @not_started
    end

    test "a refused viewer is told only that they are refused", %{conn: conn} do
      conn = viewer_conn(conn, %{"can_view" => false})

      assert {:error, {:redirect, %{to: "/unstarted/forbidden"}}} = live(conn, "/unstarted")

      page = get(conn, "/unstarted/forbidden")
      assert page.status == 403
      assert forbidden_text(page) == @refused
    end

    test "on_mount redirects when the instance stops after the page load decided access" do
      session = %{
        "cupel_access" => %{"allowed" => true, "reason" => nil, "scopes" => :all},
        "cupel_path" => "/unstarted",
        "cupel_config" => {Cupel.Web.Auth, :default_config, [:cupel_test_never_started]},
        "cupel_live_socket_path" => "/live"
      }

      socket = %Phoenix.LiveView.Socket{}

      assert {:halt, %Phoenix.LiveView.Socket{redirected: {:redirect, %{to: to}}}} =
               Auth.on_mount(:default, %{}, session, socket)

      assert to == "/unstarted/forbidden"
    end
  end

  # TC-1.10.6
  describe "a failing resolver fails closed" do
    setup do
      inst = unique_name()
      ref = make_ref()
      test_pid = self()
      handler_id = {__MODULE__, ref}

      :telemetry.attach(
        handler_id,
        [:cupel, :resolver, :error],
        fn _event, measurements, %{name: name} = metadata, _ ->
          if name == inst, do: send(test_pid, {:resolver_error, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      {:ok, inst: inst}
    end

    test "a resolver that raises, or returns scopes outside its contract", %{
      conn: conn,
      inst: inst
    } do
      # capture_log sees every process's log lines, and other async tests log too (the
      # no-redactor warning), so only lines carrying this process's pid count. The refusals
      # all happen in this process: the disconnected render redirects before any mount.
      tag = "pid=#{:erlang.pid_to_list(self())}"

      log =
        capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
          for {viewer, callback} <- [
                {%{"raise" => true}, :user},
                {%{"can_view" => true, "scopes" => nil}, :scopes},
                {%{"can_view" => true, "scopes" => ["ok", :not_a_string]}, :scopes},
                {%{"can_view" => "yes"}, :can_view?}
              ] do
            viewer_conn = viewer_conn(conn, viewer, %{name: inst})

            assert {:error, {:redirect, %{to: "/cupel/forbidden"}}} = live(viewer_conn, "/cupel")

            assert_received {:resolver_error, %{count: 1},
                             %{
                               name: ^inst,
                               resolver: Cupel.Test.Resolver,
                               callback: ^callback,
                               reason: reason
                             }}

            assert is_binary(reason)

            forbidden = get(viewer_conn, "/cupel/forbidden")
            assert forbidden.status == 403
            assert forbidden_text(forbidden) == @refused
          end
        end)

      assert log |> String.split("\n") |> Enum.filter(&String.contains?(&1, tag)) == []
    end

    test "the log capture sees a line this process logs", %{conn: _conn} do
      # Guards the filter above: a line logged by this process must be found by it.
      tag = "pid=#{:erlang.pid_to_list(self())}"

      log =
        capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
          require Logger
          Logger.error("resolver said something")
        end)

      assert [line] = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, tag))
      assert line =~ "resolver said something"
    end

    # Gap analysis G2: the exception's module, never its message, which can quote host data.
    test "the reason is the exception's module", %{conn: conn, inst: inst} do
      conn = viewer_conn(conn, %{"raise" => true}, %{name: inst})
      live(conn, "/cupel")

      assert_received {:resolver_error, _, %{reason: reason}}
      assert reason =~ ~r/^[A-Z][A-Za-z0-9_.]*$/
      refute reason =~ "resolver data source unreachable"
    end
  end

  # TC-1.10.7
  describe "assets" do
    test "are served from the compiled-in files with immutable caching", %{conn: conn} do
      for {kind, file, type} <- [
            {:css, "cupel.css", "text/css"},
            {:js, "cupel.js", "text/javascript"}
          ] do
        resp = get(conn, "/cupel/#{kind}-" <> Assets.current_hash(kind))

        assert resp.status == 200
        assert resp.resp_body == File.read!(Application.app_dir(:cupel, "priv/static/#{file}"))
        assert get_resp_header(resp, "content-type") == [type]

        assert get_resp_header(resp, "cache-control") == [
                 "public, max-age=31536000, immutable"
               ]
      end
    end

    test "pass the host's :protect_from_forgery, as a <script> tag loads them", %{conn: conn} do
      # Phoenix.ConnTest skips CSRF protection by default; a browser's <script> GET does not.
      resp =
        conn
        |> put_private(:plug_skip_csrf_protection, false)
        |> get("/cupel/js-" <> Assets.current_hash(:js))

      assert resp.status == 200
    end

    test "the hash is the md5 of the file" do
      css = File.read!(Application.app_dir(:cupel, "priv/static/cupel.css"))
      assert Assets.current_hash(:css) == Base.encode16(:crypto.hash(:md5, css), case: :lower)
    end

    test "are served to a refused viewer too, so the forbidden page is styled", %{conn: conn} do
      resp = get(conn, "/locked/css-" <> Assets.current_hash(:css))
      assert resp.status == 200
    end
  end

  defp forbidden_text(conn), do: conn |> html_response(403) |> text_of("#cupel-forbidden")

  defp text_of(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end
end
