defmodule Cupel.CIWorkflowTest do
  use ExUnit.Case, async: true

  # TC-1.1.5
  test "the CI workflow names every gate and the Postgres service" do
    ci = File.read!(".github/workflows/ci.yml")

    for command <- [
          "mix format --check-formatted",
          "mix compile --warnings-as-errors",
          "mix credo --strict",
          "mix dialyzer",
          "mix test"
        ] do
      assert ci =~ command, "ci.yml lacks #{command}"
    end

    assert ci =~ "image: postgres:${{ matrix.postgres }}"
    assert ci =~ "push:"
    assert ci =~ "pull_request:"
    assert ci =~ ~S{git grep -nE 'Application\.(get|fetch|compile)_env' -- lib/}
  end

  # Hardening #11 items 40 to 42: the suite runs on the oldest and newest supported
  # Elixir/OTP, on Postgres 12 (the floor) and 16, and once with every runtime dependency at
  # its floor. The oldest pair is the one mix.exs requires.
  test "the CI matrix covers the version floors" do
    ci = File.read!(".github/workflows/ci.yml")
    {:ok, requirement} = Version.parse_requirement(Mix.Project.config()[:elixir])

    assert [_ | _] =
             rows =
             Regex.scan(~r/- elixir: "([\d.]+)"\n\s+otp: "(\d+)"\n\s+postgres: "(\d+)"/, ci)

    pairs = for [_, elixir, otp, postgres] <- rows, do: {elixir, otp, postgres}

    assert {"1.20", "28", "16"} in pairs
    assert {"1.17", "26", "12"} in pairs
    assert Version.match?(Version.parse!("1.17.0"), requirement)
    refute Version.match?(Version.parse!("1.16.3"), requirement)

    assert ci =~ "lowest_deps: true"
    assert ci =~ "CUPEL_LOWEST_DEPS: ${{ matrix.lowest_deps && '1' || '' }}"
    assert ci =~ "mix deps.unlock --all"
    assert ci =~ "mix deps.get --only test"
  end

  # Hardening #11 item 43: every action is pinned to a full commit SHA, its tag in a comment.
  test "every action is pinned to a commit SHA" do
    uses =
      ".github/workflows/ci.yml"
      |> File.read!()
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ ~r/^\s*(- )?uses: /))

    assert [_ | _] = uses

    for line <- uses do
      assert line =~ ~r/uses: [\w.-]+\/[\w.-]+@[0-9a-f]{40} # v\d+\.\d+\.\d+$/,
             "not pinned to a SHA with its tag: #{line}"
    end
  end

  # US-1.10: built assets must be fresh, and the browser specs run against `mix dev`.
  test "the CI workflow rebuilds the assets and runs the e2e specs" do
    ci = File.read!(".github/workflows/ci.yml")

    assert ci =~ "mix assets.build"
    assert ci =~ "git diff --exit-code priv/static"
    assert ci =~ "npx playwright test"
  end

  # TC-1.7.1: the package compiles without the optional OpenTelemetry deps.
  test "the CI workflow compiles without the optional deps and checks the exporter is absent" do
    ci = File.read!(".github/workflows/ci.yml")

    assert ci =~ "mix compile --no-optional-deps --warnings-as-errors"
    assert ci =~ "false = Code.ensure_loaded?(Cupel.OpenTelemetry.Exporter)"
  end
end
