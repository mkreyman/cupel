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
    # start_supervised!/1 returns after init/1 ran, and the handler sends synchronously, so
    # every event is already in the mailbox when the start returns.
    defp boot_logs(opts) do
      LogCapture.forward(opts[:name])
      start_supervised!({Cupel, opts})
      drain([])
    end

    defp drain(acc) do
      receive do
        {:cupel_log, level, message} -> drain([{level, message} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    # TC-1.4.6 (AC-1.4.8)
    test "is logged once, at warning level, when no redactor is configured" do
      logs = boot_logs(name: unique_name(), repo: Cupel.Test.Repo)

      assert logs == [
               {:warning, "No redactor is configured. Message content is stored as sent."}
             ]
    end

    # TC-1.4.6 (AC-1.4.8)
    test "is not logged when a redactor is configured" do
      logs =
        boot_logs(
          name: unique_name(),
          repo: Cupel.Test.Repo,
          redactors: [{Cupel.Redactor.DropKeys, keys: ["x"]}]
        )

      assert logs == []
    end
  end

  test "child_spec/1 is keyed by the instance name" do
    assert %{id: {Cupel, :other}, type: :supervisor, restart: :transient} =
             Cupel.child_spec(name: :other, repo: Cupel.Test.Repo)

    assert %{id: {Cupel, Cupel}} = Cupel.child_spec(repo: Cupel.Test.Repo)
  end
end
