defmodule CupelTest do
  use Cupel.DataCase, async: true

  alias Cupel.Config
  alias Cupel.Test.LogCapture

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

  describe "the no-redactor boot warning" do
    # The instance logs from its own supervisor process with `cupel: name` metadata, so the
    # test forwards only that instance's events (other async tests start instances too).
    # The forwarded event and start_supervised!/1's reply come from different processes,
    # and Erlang orders messages only per sender, so the event can arrive after the start
    # returns: the tests wait for it rather than read the mailbox once.
    defp boot(opts) do
      LogCapture.forward(opts[:name])
      start_supervised!({Cupel, opts})
    end

    # TC-1.4.6 (AC-1.4.8)
    test "is logged once, at warning level, when no redactor is configured" do
      boot(name: unique_name(), repo: Cupel.Test.Repo)

      # Up to 1 s: under the full parallel suite the logger can deliver after the default
      # 100 ms; assert_receive returns as soon as the event arrives.
      assert_receive {:cupel_log, :warning,
                      "No redactor is configured. Message content is stored as sent."},
                     1_000

      refute_receive {:cupel_log, _, _}, 100
    end

    # TC-1.4.6 (AC-1.4.8)
    test "is not logged when a redactor is configured" do
      boot(
        name: unique_name(),
        repo: Cupel.Test.Repo,
        redactors: [{Cupel.Redactor.DropKeys, keys: ["x"]}]
      )

      refute_receive {:cupel_log, _, _}, 100
    end
  end

  test "child_spec/1 is keyed by the instance name" do
    assert %{id: {Cupel, :other}, type: :supervisor, restart: :transient} =
             Cupel.child_spec(name: :other, repo: Cupel.Test.Repo)

    assert %{id: {Cupel, Cupel}} = Cupel.child_spec(repo: Cupel.Test.Repo)
  end
end
