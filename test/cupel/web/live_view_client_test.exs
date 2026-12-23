defmodule Cupel.Web.LiveViewClientTest do
  # Hardening #11 item 25: the dashboard ships a prebuilt LiveView client (priv/static/
  # cupel.js), so the server library a host resolves must be the same minor release. The
  # requirement in mix.exs pins the minor, and the bundled client matches the locked one.
  use ExUnit.Case, async: true

  @js Path.expand("../../../priv/static/cupel.js", __DIR__)

  defp minor(version) do
    %Version{major: major, minor: minor} = Version.parse!(version)
    {major, minor}
  end

  test "the bundled client is the minor release of the phoenix_live_view in use" do
    [_, client] = Regex.run(~r/version\(\)\{return"(\d+\.\d+\.\d+)"\}/, File.read!(@js))
    server = to_string(Application.spec(:phoenix_live_view, :vsn))

    assert minor(client) == minor(server)
  end

  # Before 1.2.17 a crafted join skips a live_session's on_mount hooks, and Cupel.Web.Auth
  # is one (CVE-2026-126334, CVE-2026-147458).
  @first_safe "1.2.17"

  test "mix.exs admits only that minor release, from the first that cannot skip Auth" do
    {_, requirement} = List.keyfind(Mix.Project.config()[:deps], :phoenix_live_view, 0)
    [_, client] = Regex.run(~r/version\(\)\{return"(\d+\.\d+\.\d+)"\}/, File.read!(@js))
    {major, minor} = minor(client)

    assert Version.match?(@first_safe, requirement)
    refute Version.match?("1.2.16", requirement)
    refute Version.match?("#{major}.#{minor + 1}.0", requirement)
    refute Version.match?("#{major + 1}.0.0", requirement)
  end
end
