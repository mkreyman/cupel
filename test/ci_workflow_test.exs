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
end
