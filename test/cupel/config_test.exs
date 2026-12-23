defmodule Cupel.ConfigTest.MySQLRepo do
  @moduledoc false
  # Only what Config.validate!/1 reads of an Ecto repo.
  @spec __adapter__() :: module()
  def __adapter__, do: Ecto.Adapters.MyXQL
end

defmodule Cupel.ConfigTest do
  use ExUnit.Case, async: true

  alias Cupel.Config

  describe "validate!/1" do
    # TC-1.1.1
    test "fills defaults" do
      assert %Config{name: Cupel, repo: Cupel.Test.Repo, prefix: "public"} =
               Config.validate!(repo: Cupel.Test.Repo)
    end

    # US-1.14 config keys
    test "eval_concurrency and eval_timeout_ms default to 4 and 60,000 and must be positive" do
      assert %Config{eval_concurrency: 4, eval_timeout_ms: 60_000} =
               Config.validate!(repo: Cupel.Test.Repo)

      assert %Config{eval_concurrency: 2, eval_timeout_ms: 10} =
               Config.validate!(repo: Cupel.Test.Repo, eval_concurrency: 2, eval_timeout_ms: 10)

      assert_raise ArgumentError, ~r/:eval_concurrency must be/, fn ->
        Config.validate!(repo: Cupel.Test.Repo, eval_concurrency: 0)
      end

      assert_raise ArgumentError, ~r/:eval_timeout_ms must be/, fn ->
        Config.validate!(repo: Cupel.Test.Repo, eval_timeout_ms: -1)
      end
    end

    # #10
    test "query_sql_repo defaults to nil and must be a module or nil" do
      assert %Config{query_sql_repo: nil} = Config.validate!(repo: Cupel.Test.Repo)

      assert %Config{query_sql_repo: Cupel.Test.ReaderRepo} =
               Config.validate!(repo: Cupel.Test.Repo, query_sql_repo: Cupel.Test.ReaderRepo)

      assert %Config{query_sql_repo: nil} =
               Config.validate!(repo: Cupel.Test.Repo, query_sql_repo: nil)

      assert_raise ArgumentError, ~r/:query_sql_repo must be a module or nil/, fn ->
        Config.validate!(repo: Cupel.Test.Repo, query_sql_repo: "reader")
      end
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
      assert_raise ArgumentError,
                   "Cupel option :prefix must be a schema name matching " <>
                     "^[A-Za-z_][A-Za-z0-9_]{0,62}$, got: 1",
                   fn ->
                     Config.validate!(repo: Cupel.Test.Repo, prefix: 1)
                   end

      assert_raise ArgumentError, "Cupel option :repo must be a module, got: \"Repo\"", fn ->
        Config.validate!(repo: "Repo")
      end
    end

    # Hardening #11 item 37: the prefix names a Postgres schema, so it must be a plain
    # identifier, as Cupel.Migration requires.
    test "refuses a :prefix that is not a plain identifier" do
      for bad <- ["a$$b", ~s(a"b), "a b", "1abc", "a-b", "", String.duplicate("a", 64)] do
        assert_raise ArgumentError, ~r/:prefix must be a schema name matching/, fn ->
          Config.validate!(repo: Cupel.Test.Repo, prefix: bad)
        end
      end

      for good <- ["public", "_cupel", "Tenant_9", String.duplicate("a", 63)] do
        assert %Config{prefix: ^good} = Config.validate!(repo: Cupel.Test.Repo, prefix: good)
      end
    end

    test "refuses nil, true or false as :name" do
      for bad <- [nil, true, false] do
        assert_raise ArgumentError,
                     "Cupel option :name must be an atom other than nil, true or false, got: #{inspect(bad)}",
                     fn -> Config.validate!(repo: Cupel.Test.Repo, name: bad) end
      end

      assert %Config{name: :mine} = Config.validate!(repo: Cupel.Test.Repo, name: :mine)

      assert_raise ArgumentError, ~r/:name/, fn ->
        Cupel.start_link(repo: Cupel.Test.Repo, name: nil)
      end
    end

    # Hardening #11 items 11 and 12.
    test "max_writer_bytes defaults to 32 MiB and max_span_bytes to 1 MiB" do
      assert %Config{max_writer_bytes: 33_554_432, max_span_bytes: 1_048_576} =
               Config.validate!(repo: Cupel.Test.Repo)

      assert %Config{max_span_bytes: 10} =
               Config.validate!(repo: Cupel.Test.Repo, max_span_bytes: 10)

      assert_raise ArgumentError, ~r/:max_span_bytes must be a positive integer/, fn ->
        Config.validate!(repo: Cupel.Test.Repo, max_span_bytes: 0)
      end
    end

    # Hardening #11 item 9: the writer's byte count belongs to the configuration, never to
    # a global, and is not an option a host can pass.
    test "every validated configuration carries its own writer byte counter" do
      a = Config.validate!(repo: Cupel.Test.Repo)
      b = Config.validate!(repo: Cupel.Test.Repo)
      :counters.add(a.writer_bytes, 1, 7)
      assert :counters.get(a.writer_bytes, 1) == 7
      assert :counters.get(b.writer_bytes, 1) == 0

      assert_raise ArgumentError, "unknown Cupel option :writer_bytes", fn ->
        Config.validate!(repo: Cupel.Test.Repo, writer_bytes: a.writer_bytes)
      end
    end

    # Hardening #11 item 15.
    test "refuses an Ecto repo whose adapter is not Postgres" do
      assert_raise ArgumentError,
                   ~r/Cupel needs a Postgres repo: Cupel.ConfigTest.MySQLRepo uses Ecto.Adapters.MyXQL/,
                   fn -> Config.validate!(repo: Cupel.ConfigTest.MySQLRepo) end

      assert %Config{} = Config.validate!(repo: Cupel.Test.Repo)
      # A module that is no Ecto repo (a test double) or is not loaded is not checked.
      assert %Config{} = Config.validate!(repo: Cupel.Test.FailingRepo)
      assert %Config{} = Config.validate!(repo: MyApp.NotLoaded)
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
