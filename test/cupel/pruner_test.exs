defmodule Cupel.PrunerTest do
  use Cupel.DataCase, async: true

  import Ecto.Query
  import Cupel.Test.LogCapture

  alias Cupel.{Config, Pruner, Span, Store}
  alias Ecto.Adapters.SQL.Sandbox

  @cutoff ~U[2026-01-01 00:00:00.000000Z]

  defmodule MigrateV1 do
    @moduledoc false
    use Ecto.Migration
    @spec up() :: :ok
    def up, do: Cupel.Migration.up(version: 1, prefix: prefix())
  end

  defp insert!(spans, config \\ config()) do
    assert {:ok, %{inserted: n}} = Store.insert_all(spans, config: config)
    assert n == length(spans)
    spans
  end

  defp at(offset_us), do: DateTime.add(@cutoff, offset_us, :microsecond)

  defp started_ats(prefix \\ "public") do
    from(s in Span, select: s.started_at, order_by: s.started_at)
    |> Repo.all(prefix: prefix)
  end

  # A schema of its own, migrated to version 1 (as TC-1.2.1 does), so the test's rows
  # never meet another test's.
  defp migrate_prefix!(repo \\ Repo) do
    prefix = "sl_prune_#{System.unique_integer([:positive])}"
    repo.query!(~s(CREATE SCHEMA IF NOT EXISTS "#{prefix}"))
    version = 99_000_000_000_000 + System.unique_integer([:positive, :monotonic])

    :ok =
      Ecto.Migrator.up(repo, version, MigrateV1,
        prefix: prefix,
        log: false,
        migration_lock: false
      )

    {prefix, version}
  end

  defp attach_run_handler(name) do
    id = "pruner-run-#{System.unique_integer([:positive])}"
    test = self()

    :ok =
      :telemetry.attach(
        id,
        [:cupel, :pruner, :run],
        fn
          _event, measurements, %{name: ^name} = metadata, _ ->
            send(test, {:pruner_run, measurements, metadata})

          _event, _measurements, _metadata, _ ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defmodule RecordingRepo do
    @moduledoc false
    # Reports the options of each delete_all to the calling process, then runs it on the
    # test repo.
    alias Cupel.Test.Repo

    @spec delete_all(term(), keyword()) :: {non_neg_integer(), nil | [term()]}
    def delete_all(query, opts) do
      send(self(), {:delete_all_opts, opts})
      Repo.delete_all(query, opts)
    end
  end

  defp start_pruner(config, extra \\ []) do
    test = self()

    send_after = fn dest, msg, ms ->
      send(test, {:scheduled, msg, ms})
      Process.send_after(dest, msg, ms)
    end

    opts =
      Keyword.merge(
        [
          config: config,
          name: :"pruner_#{System.unique_integer([:positive])}",
          send_after: send_after
        ],
        extra
      )

    pid = start_supervised!({Pruner, opts})
    Sandbox.allow(Repo, self(), pid)
    pid
  end

  describe "prune/2" do
    # TC-1.9.1 (AC-1.9.1)
    test "deletes before the cutoff and keeps the boundary" do
      insert!([
        span(started_at: at(-1)),
        span(started_at: @cutoff),
        span(started_at: at(86_400_000_000))
      ])

      assert Pruner.prune(Repo, cutoff: @cutoff) == {:ok, %{deleted: 1, batches: 1, more: false}}
      assert started_ats() == [@cutoff, at(86_400_000_000)]
    end

    # TC-1.9.2 (AC-1.9.2)
    test "loops in batches until a short batch" do
      old = for i <- 1..5, do: span(started_at: at(-i))
      new = for i <- 1..2, do: span(started_at: at(i))
      insert!(old ++ new)

      assert Pruner.prune(Repo, cutoff: @cutoff, batch_size: 2) ==
               {:ok, %{deleted: 5, batches: 3, more: false}}

      assert length(started_ats()) == 2

      # A full last batch takes one more, empty, statement to see that nothing is left.
      insert!(for i <- 1..4, do: span(started_at: at(-i)))

      assert Pruner.prune(Repo, cutoff: @cutoff, batch_size: 2) ==
               {:ok, %{deleted: 4, batches: 3, more: false}}

      assert Pruner.prune(Repo, cutoff: @cutoff) == {:ok, %{deleted: 0, batches: 1, more: false}}
    end

    # TC-1.9.2 (AC-1.9.2): a statement never deletes more than its batch, whatever join the
    # planner picks. A nested loop rescans the id query once per outer row, and a rescan of
    # `LIMIT n FOR UPDATE SKIP LOCKED` skips the rows this statement already deleted and
    # returns the next n, so an inlined subquery deleted every old row in one statement.
    test "a batch stays bounded under a nested-loop plan" do
      Repo.query!("SET LOCAL enable_hashjoin = off")
      Repo.query!("SET LOCAL enable_mergejoin = off")
      insert!(for i <- 1..6, do: span(started_at: at(-i)))

      assert Pruner.prune(Repo, cutoff: @cutoff, batch_size: 2) ==
               {:ok, %{deleted: 6, batches: 4, more: false}}
    end

    # TC-1.9.3 (AC-1.9.3)
    test "a trace straddling the cutoff keeps its newer spans" do
      [root | children] =
        trace(spans: 3)
        |> Enum.with_index()
        |> Enum.map(fn
          {span, 0} -> %{span | started_at: at(-1_000_000)}
          {span, _} -> %{span | started_at: at(1_000_000)}
        end)

      insert!([root | children])

      assert {:ok, %{deleted: 1}} = Pruner.prune(Repo, cutoff: @cutoff)

      remaining = Repo.all(from s in Span, where: s.trace_id == ^root.trace_id)

      assert Enum.map(remaining, & &1.span_id) |> Enum.sort() ==
               children |> Enum.map(& &1.span_id) |> Enum.sort()

      assert Enum.all?(remaining, &(&1.parent_span_id == root.span_id))
    end

    # TC-1.9.5 (AC-1.9.5)
    test "emits one :run event, under this instance's name" do
      inst = unique_name()
      attach_run_handler(inst)
      insert!(for i <- 1..3, do: span(started_at: at(-i)))

      assert {:ok, %{deleted: 3, batches: 1}} = Pruner.prune(Repo, cutoff: @cutoff, name: inst)

      assert_received {:pruner_run, %{deleted: 3, batches: 1, duration: duration} = measured,
                       %{name: ^inst, cutoff: @cutoff, result: :ok, more: false}}

      assert Map.keys(measured) |> Enum.sort() == [:batches, :deleted, :duration]
      assert is_integer(duration) and duration >= 0
      refute_received {:pruner_run, _, _}
    end

    # TC-1.9.7 (AC-1.9.7): the function reports a database failure instead of raising
    test "a failing delete returns the error and reports it with the rows deleted so far" do
      inst = unique_name()
      attach_run_handler(inst)

      assert {:error, :unavailable} =
               Pruner.prune(Cupel.Test.FailingRepo, cutoff: @cutoff, name: inst)

      assert_received {:pruner_run, %{deleted: 0, batches: 0},
                       %{name: ^inst, result: {:error, :unavailable}}}

      assert {:error, :timeout} =
               Pruner.prune(Cupel.Test.TimeoutRepo, cutoff: @cutoff, name: inst)

      assert {:error, :unavailable} =
               Pruner.prune(Cupel.Test.UnstartedRepo, cutoff: @cutoff, name: inst)
    end

    # Hardening #11 item 35: a host that starts Cupel under its Ecto sandbox in :manual
    # mode prunes from a process that owns no connection. Store.guard/1 turns that
    # DBConnection.OwnershipError into an error instead of a crash.
    test "a process with no sandbox connection gets an error, not a raise" do
      result =
        fn ->
          Process.delete(:"$callers")
          Pruner.prune(Repo, cutoff: @cutoff)
        end
        |> Task.async()
        |> Task.await()

      assert result == {:error, :unavailable}
    end

    # Hardening #11 item 6: Cupel's deletes are not logged as host queries and carry
    # cupel: true in their telemetry, so a host (or an OpenTelemetry Ecto handler) can
    # tell them apart.
    test "each delete passes log: false and telemetry_options: [cupel: true]" do
      insert!(for i <- 1..3, do: span(started_at: at(-i)))

      assert {:ok, %{deleted: 3}} = Pruner.prune(RecordingRepo, cutoff: @cutoff)
      assert_received {:delete_all_opts, opts}
      assert opts[:log] == false
      assert opts[:telemetry_options] == [cupel: true]
    end

    # Hardening #11 item 34: a backlog is worked through max_batches statements per call;
    # the result says more rows may be left.
    test "stops after max_batches and says more may be left" do
      insert!(for i <- 1..5, do: span(started_at: at(-i)))

      assert Pruner.prune(Repo, cutoff: @cutoff, batch_size: 2, max_batches: 2) ==
               {:ok, %{deleted: 4, batches: 2, more: true}}

      assert Pruner.prune(Repo, cutoff: @cutoff, batch_size: 2, max_batches: 2) ==
               {:ok, %{deleted: 1, batches: 1, more: false}}
    end

    # TC-1.9.10 (AC-1.9.1)
    test "deletes in the given prefix only" do
      {prefix, _} = migrate_prefix!()
      insert!([span(started_at: at(-2)), span(started_at: at(-1))], config(prefix: prefix))
      insert!([span(started_at: at(-2)), span(started_at: at(-1))])

      assert Pruner.prune(Repo, cutoff: @cutoff, prefix: prefix) ==
               {:ok, %{deleted: 2, batches: 1, more: false}}

      assert started_ats(prefix) == []
      assert length(started_ats()) == 2
    end
  end

  # Runs `fun` on a connection of its own, outside the test's sandbox, so what it writes is
  # committed. The process drops $callers first: Ecto.Migrator runs a migration in a child
  # process, which would otherwise find the test's sandbox connection through $callers and
  # build the table inside the test's transaction.
  defp committed(fun) do
    fn ->
      Process.delete(:"$callers")
      Sandbox.unboxed_run(Repo, fun)
    end
    |> Task.async()
    |> Task.await(30_000)
  end

  # TC-1.9.4 (AC-1.9.4): committed rows in a schema of their own, two connections at once.
  # The rows live in a throwaway schema rather than public under a trace-id prefix, so no
  # sandboxed test's prune can see (and lock) them while the race runs.
  test "two concurrent prunes on separate connections share the rows" do
    {prefix, version} = committed(fn -> migrate_prefix!() end)

    on_exit(fn ->
      committed(fn ->
        Repo.query!(~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE))
        Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [version])
      end)
    end)

    day = ~U[2000-01-01 00:00:00.000000Z]
    spans = for i <- 1..3_000, do: span(started_at: DateTime.add(day, i, :second))

    committed(fn -> insert!(spans, config(prefix: prefix)) end)

    test = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(test, {:ready, self()})

            receive do
              :go -> :ok
            end

            Pruner.prune(Repo, cutoff: ~U[2000-01-03 00:00:00Z], batch_size: 500, prefix: prefix)
          end)
        end)
      end

    pids =
      for _ <- tasks do
        assert_receive {:ready, pid}, 5_000
        pid
      end

    Enum.each(pids, &send(&1, :go))

    results = Task.await_many(tasks, 30_000)
    assert [{:ok, %{deleted: a}}, {:ok, %{deleted: b}}] = results
    assert a + b == 3_000
    assert committed(fn -> started_ats(prefix) end) == []
  end

  # AC-1.9.4's "each batch selects its rows FOR UPDATE SKIP LOCKED": a row another
  # connection holds is skipped, not waited on. With a plain FOR UPDATE the prune blocks
  # until the lock is released, and the yield below times out.
  test "a prune skips a row another connection has locked instead of waiting on it" do
    {prefix, version} = committed(fn -> migrate_prefix!() end)

    on_exit(fn ->
      committed(fn ->
        Repo.query!(~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE))
        Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [version])
      end)
    end)

    day = ~U[2000-01-01 00:00:00.000000Z]
    [held | _] = spans = for i <- 1..3, do: span(started_at: DateTime.add(day, i, :second))
    committed(fn -> insert!(spans, config(prefix: prefix)) end)

    test = self()

    locker =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transaction(fn ->
            Repo.query!(
              ~s(SELECT 1 FROM "#{prefix}".cupel_spans WHERE span_id = $1 FOR UPDATE),
              [held.span_id]
            )

            send(test, :locked)

            receive do
              :release -> :ok
            end
          end)
        end)
      end)

    assert_receive :locked, 5_000

    pruner =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Pruner.prune(Repo, cutoff: ~U[2000-01-03 00:00:00Z], batch_size: 500, prefix: prefix)
        end)
      end)

    result = Task.yield(pruner, 5_000)
    send(locker.pid, :release)
    Task.await(locker)
    if result == nil, do: Task.shutdown(pruner, :brutal_kill)

    assert {:ok, {:ok, %{deleted: 2}}} = result
    assert length(committed(fn -> started_ats(prefix) end)) == 1
  end

  describe "the Pruner process" do
    # TC-1.9.6 (AC-1.9.6)
    test "computes the cutoff from the injected clock and reschedules" do
      config =
        config(retention: {1, :day}, prune_interval: 3_600_000, prune_initial_delay: 1_800_000)

      kept = ~U[2026-01-09 12:00:00.000000Z]
      insert!([span(started_at: ~U[2026-01-08 00:00:00.000000Z]), span(started_at: kept)])

      pid = start_pruner(config, now: fn -> ~U[2026-01-10 00:00:00Z] end)
      assert_received {:scheduled, :prune, 1_800_000}

      send(pid, :prune)
      state = :sys.get_state(pid)

      assert started_ats() == [kept]
      assert_received {:scheduled, :prune, 3_600_000}
      assert is_reference(state.timer)
      assert Process.read_timer(state.timer) in 3_590_000..3_600_000
    end

    # TC-1.9.7 (AC-1.9.7)
    test "a failing delete is reported as telemetry, logs nothing, and the process survives" do
      inst = unique_name()
      attach_run_handler(inst)

      config =
        config(name: inst, repo: Cupel.Test.FailingRepo, prune_initial_delay: 3_600_000)

      pid = start_pruner(config)

      # capture_log sees every process's lines, and other async tests log too (the
      # no-redactor warning), so only lines from this test or the pruner count.
      tags = ["pid=#{:erlang.pid_to_list(self())}", "pid=#{:erlang.pid_to_list(pid)}"]

      log =
        capture_log([format: "$metadata$message\n", metadata: [:pid]], fn ->
          send(pid, :prune)
          :sys.get_state(pid)
        end)

      assert Process.alive?(pid)
      assert log |> String.split("\n") |> Enum.filter(&String.contains?(&1, tags)) == []

      assert_received {:pruner_run, %{deleted: 0}, %{name: ^inst, result: {:error, :unavailable}}}

      assert_received {:scheduled, :prune, 3_600_000}
      assert is_reference(:sys.get_state(pid).timer)
    end

    # Hardening #11 item 34: a run that stops at max_batches with rows left continues
    # after continue_after through the injected send_after, not after prune_interval, and
    # the run that finishes the backlog goes back to prune_interval.
    test "a backlog continues after continue_after, then returns to prune_interval" do
      test = self()
      # Reports each schedule and fires nothing, so the test sends every :prune itself.
      send_after = fn _dest, msg, ms ->
        send(test, {:scheduled, msg, ms})
        make_ref()
      end

      config =
        config(retention: {1, :day}, prune_interval: 3_600_000, prune_initial_delay: 1_800_000)

      insert!(for i <- 1..3, do: span(started_at: at(-i)))

      pid =
        start_pruner(config,
          now: fn -> DateTime.add(@cutoff, 1, :day) end,
          send_after: send_after,
          batch_size: 2,
          max_batches: 1,
          continue_after: 7
        )

      assert_received {:scheduled, :prune, 1_800_000}

      send(pid, :prune)
      :sys.get_state(pid)
      assert_received {:scheduled, :prune, 7}
      assert length(started_ats()) == 1

      send(pid, :prune)
      :sys.get_state(pid)
      assert_received {:scheduled, :prune, 3_600_000}
      assert started_ats() == []
    end

    # Hardening #11 item 36: with no :now option the pruner reads the instance's clock.
    test "defaults to config.now" do
      inst = unique_name()
      attach_run_handler(inst)

      pid =
        start_pruner(config(name: inst, prune_initial_delay: 3_600_000, now: fn -> @cutoff end))

      send(pid, :prune)
      :sys.get_state(pid)

      cutoff = DateTime.add(@cutoff, -30, :day)
      assert_received {:pruner_run, _, %{cutoff: ^cutoff, result: :ok}}
    end

    # TC-1.9.10 (AC-1.9.6)
    test "deletes in the configured prefix" do
      {prefix, _} = migrate_prefix!()
      insert!([span(started_at: at(-2)), span(started_at: at(-1))], config(prefix: prefix))
      insert!([span(started_at: at(-2)), span(started_at: at(-1))])

      config = config(prefix: prefix, retention: {1, :day}, prune_initial_delay: 3_600_000)
      pid = start_pruner(config, now: fn -> DateTime.add(@cutoff, 1, :day) end)

      send(pid, :prune)
      :sys.get_state(pid)

      assert started_ats(prefix) == []
      assert length(started_ats()) == 2
    end

    # AC-1.9.5: the process reports under its instance's name
    test "emits the run event under config.name" do
      inst = unique_name()
      attach_run_handler(inst)

      pid =
        start_pruner(config(name: inst, prune_initial_delay: 3_600_000), now: fn -> @cutoff end)

      send(pid, :prune)
      :sys.get_state(pid)

      cutoff = DateTime.add(@cutoff, -30, :day)
      assert_received {:pruner_run, %{deleted: 0, batches: 1}, %{cutoff: ^cutoff, result: :ok}}
    end

    # TC-1.9.9 (AC-1.9.6)
    test "the Cupel supervisor starts the pruner under the instance's name" do
      name = unique_name()
      start_supervised!({Cupel, name: name, repo: Repo, redactors: [Cupel.Redactor.DropKeys]})
      await_work_tree(name)

      # `Pruner` is aliased to Cupel.Pruner in this file, so the bare segment is a string.
      pid = Process.whereis(Module.concat(name, "Pruner"))
      assert is_pid(pid)
      assert %{config: %Config{name: ^name}} = :sys.get_state(pid)
      assert Module.concat(Cupel, "Pruner") == Cupel.Pruner
    end
  end

  describe "Config" do
    # TC-1.9.8 (AC-1.9.8)
    test "defaults retention and the pruner timings" do
      assert %Config{
               retention: {30, :day},
               prune_interval: 3_600_000,
               prune_initial_delay: 60_000
             } =
               Config.validate!(repo: Repo)

      assert %Config{retention: {6, :hour}} = Config.validate!(repo: Repo, retention: {6, :hour})

      assert %Config{retention: {5, :minute}} =
               Config.validate!(repo: Repo, retention: {5, :minute})
    end

    # TC-1.9.8 (AC-1.9.8)
    test "refuses bad values, naming the key and the value" do
      for bad <- [{0, :day}, 30, {1, :week}, {1.5, :day}, nil] do
        assert_raise ArgumentError, ~r/:retention .*#{Regex.escape(inspect(bad))}/, fn ->
          Config.validate!(repo: Repo, retention: bad)
        end
      end

      for key <- [:prune_interval, :prune_initial_delay], bad <- [-1, 0, 1.0] do
        assert_raise ArgumentError, ~r/#{inspect(key)} .*#{Regex.escape(inspect(bad))}/, fn ->
          Config.validate!([repo: Repo] ++ [{key, bad}])
        end
      end
    end
  end
end
