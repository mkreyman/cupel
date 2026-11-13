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

  test "mix.exs admits only that minor release" do
    {_, requirement} = List.keyfind(Mix.Project.config()[:deps], :phoenix_live_view, 0)
    [_, client] = Regex.run(~r/version\(\)\{return"(\d+\.\d+\.\d+)"\}/, File.read!(@js))
    {major, minor} = minor(client)

    assert Version.match?("#{major}.#{minor}.0", requirement)
    refute Version.match?("#{major}.#{minor + 1}.0", requirement)
    refute Version.match?("#{major + 1}.0.0", requirement)
  end
end
