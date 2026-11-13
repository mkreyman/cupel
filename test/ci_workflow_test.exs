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

    assert ci =~ "image: postgres:16"
    assert ci =~ "push:"
    assert ci =~ "pull_request:"
    assert ci =~ ~S{git grep -nE 'Application\.(get|fetch|compile)_env' -- lib/}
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
