defmodule CupelTest do
  use Cupel.DataCase, async: true

  alias Cupel.Config

  # TC-1.1.2
  test "start_link stores the config under its own name" do
    name = unique_name()
    start_supervised!({Cupel, name: name, repo: Cupel.Test.Repo})

    assert %Config{name: ^name, repo: Cupel.Test.Repo, prefix: "public"} = Config.get(name)
    assert {:ok, %Config{name: ^name}} = Config.fetch(name)
  end

  test "start_link refuses a bad option" do
    assert_raise ArgumentError, "unknown Cupel option :repoo", fn ->
      Cupel.start_link(name: unique_name(), repo: Cupel.Test.Repo, repoo: 1)
    end
  end

  test "child_spec/1 is keyed by the instance name" do
    assert %{id: :other, type: :supervisor} =
             Cupel.child_spec(name: :other, repo: Cupel.Test.Repo)

    assert %{id: Cupel} = Cupel.child_spec(repo: Cupel.Test.Repo)
  end
end
