defmodule Cupel.FlushTest do
  # Hardening #11 item 14: a script, a release eval or a short-lived machine flushes what
  # the writer still buffers before it exits.
  use Cupel.DataCase, async: true

  alias Ecto.Adapters.SQL.Sandbox

  test "Cupel.flush/2 writes the instance's buffered spans now" do
    name = unique_name()

    start_supervised!(
      {Cupel,
       name: name,
       repo: Repo,
       redactors: [{Cupel.Redactor.DropKeys, keys: []}],
       writer_flush_interval_ms: 3_600_000}
    )

    writer = await_work_tree(name)
    Sandbox.allow(Repo, self(), writer)

    Cupel.trace("t", [instance: name], fn -> :ok end)
    assert Repo.aggregate(Cupel.Span, :count) == 0

    assert Cupel.flush(name) == :ok
    assert Repo.aggregate(Cupel.Span, :count) == 1
    assert Cupel.flush(name, :infinity) == :ok
  end

  test "Cupel.flush/2 of an instance that is not started" do
    assert Cupel.flush(unique_name()) == {:error, :not_running}
    assert Cupel.flush(unique_name(), 0) == {:error, :not_running}
  end
end
