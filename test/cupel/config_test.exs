defmodule Cupel.ConfigTest do
  use ExUnit.Case, async: true

  alias Cupel.Config

  describe "validate!/1" do
    # TC-1.1.1
    test "fills defaults" do
      assert %Config{name: Cupel, repo: Cupel.Test.Repo, prefix: "public"} =
               Config.validate!(repo: Cupel.Test.Repo)
    end

    test "refuses a missing :repo" do
      assert_raise ArgumentError,
                   "Cupel needs :repo, the Ecto repo it writes to, for example {Cupel, repo: MyApp.Repo}",
                   fn -> Config.validate!([]) end
    end

    test "refuses an unknown key" do
      assert_raise ArgumentError, "unknown Cupel option :repoo", fn ->
        Config.validate!(repo: Cupel.Test.Repo, repoo: 1)
      end
    end

    test "checks unknown keys before required ones" do
      assert_raise ArgumentError, "unknown Cupel option :prefx", fn ->
        Config.validate!(prefx: 1)
      end
    end

    test "refuses a value of the wrong type" do
      assert_raise ArgumentError, "Cupel option :prefix must be a string, got: 1", fn ->
        Config.validate!(repo: Cupel.Test.Repo, prefix: 1)
      end

      assert_raise ArgumentError, "Cupel option :repo must be a module, got: \"Repo\"", fn ->
        Config.validate!(repo: "Repo")
      end
    end

    test "refuses a non-keyword list" do
      assert_raise ArgumentError, fn -> Config.validate!([:repo]) end
      assert_raise ArgumentError, fn -> Config.validate!(%{repo: Cupel.Test.Repo}) end
    end
  end

  # TC-1.1.3
  test "get/1 for a name never started" do
    assert_raise RuntimeError,
                 "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree.",
                 fn -> Config.get(:never_started) end

    assert Config.fetch(:never_started) == :error
  end
end
