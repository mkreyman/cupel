defmodule Cupel.EvalsTest do
  use Cupel.DataCase, async: true

  import Ecto.Query

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Experiment
  alias Cupel.Result
  alias Cupel.Scorers.ExactMatch
  alias Cupel.Test.FunScorer
  alias Cupel.Test.HostCode

  setup do
    %{cfg: config([])}
  end

  defp dataset!(cfg, attrs \\ []) do
    {:ok, ds} = Datasets.create_dataset(dataset(attrs), config: cfg)
    ds
  end

  defp add!(ds, cfg, input, expected \\ %{"value" => "x"}) do
    {:ok, ex} = Datasets.add_example(ds, example(input: input, expected: expected), config: cfg)
    ex
  end

  defp results(experiment_id) do
    Repo.all(from(r in Result, where: r.experiment_id == ^experiment_id, order_by: r.example_id))
  end

  defp experiments(dataset_id, name) do
    Repo.all(from(x in Experiment, where: x.dataset_id == ^dataset_id and x.name == ^name))
  end

  # TC-1.14.1
  test "a run over three examples stores three ok results and finishes", %{cfg: cfg} do
    ds = dataset!(cfg, scope: "t1")
    exs = for q <- ~w(a b c), do: add!(ds, cfg, %{"q" => q}, %{"value" => q})

    assert {:ok, %Experiment{} = x} =
             Evals.run(ds.id, fn input -> {:ok, input["q"]} end, [ExactMatch],
               name: "v1",
               task_version: "p1",
               metadata: %{"model" => "m1"},
               config: cfg
             )

    assert x.scope == "t1"
    assert x.name == "v1"
    assert x.task_version == "p1"
    assert x.metadata == %{"model" => "m1"}
    assert %DateTime{} = x.started_at
    assert %DateTime{} = x.finished_at
    assert x.stats == %{run: 3, skipped: 0, errors: 0, timeouts: 0}

    rs = results(x.id)
    assert Enum.map(rs, & &1.example_id) == Enum.map(exs, & &1.id)
    assert Enum.all?(rs, &(&1.status == :ok))
    assert Enum.map(rs, & &1.output) == [%{"value" => "a"}, %{"value" => "b"}, %{"value" => "c"}]

    assert Enum.all?(
             rs,
             &(&1.scores == %{"exact_match" => %{"score" => 1.0, "details" => %{}}})
           )

    assert Enum.all?(rs, &(is_integer(&1.duration_us) and &1.duration_us >= 0))
  end

  test "a copied span's wrapped input arrives as the map; unwrap/1 gives the value", %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"value" => "raw prompt"})
    test = self()

    assert {:ok, _} =
             Evals.run(
               ds.id,
               fn input ->
                 send(test, {:input, input, Cupel.Example.unwrap(input)})
                 {:ok, "x"}
               end,
               [],
               name: "w",
               config: cfg
             )

    assert_received {:input, %{"value" => "raw prompt"}, "raw prompt"}
  end

  # TC-1.14.2
  test "error, raise, exit and a non-JSON output are stored and do not stop the run",
       %{cfg: cfg} do
    ds = dataset!(cfg)
    for mode <- ~w(ok error raise exit pid other), do: add!(ds, cfg, %{"mode" => mode})

    task = fn
      %{"mode" => "ok"} -> {:ok, "fine"}
      %{"mode" => "error"} -> {:error, :rate_limited}
      %{"mode" => "raise"} -> HostCode.raise!(ArgumentError, "the model said no")
      %{"mode" => "exit"} -> exit(:boom)
      %{"mode" => "pid"} -> {:ok, self()}
      %{"mode" => "other"} -> :unexpected
    end

    assert {:ok, x} = Evals.run(ds.id, task, [ExactMatch], name: "mixed", config: cfg)
    assert x.stats == %{run: 6, skipped: 0, errors: 5, timeouts: 0}

    [ok, error, raised, exited, pid, other] = results(x.id)
    assert {ok.status, ok.error} == {:ok, nil}
    assert {error.status, error.error} == {:error, ":rate_limited"}
    assert {raised.status, raised.error} == {:error, "the model said no"}
    assert {exited.status, exited.error} == {:error, ":boom"}
    assert pid.status == :error
    assert pid.error == "output is not JSON-encodable: <pid>"
    assert other.status == :error
    assert other.error =~ ":unexpected"

    for r <- [error, raised, exited, pid, other] do
      assert r.output == nil
      assert r.scores == %{}
    end

    assert x.finished_at
  end

  # r#4: a raise message with a NUL byte or invalid UTF-8, from the task or from a scorer,
  # used to fail the insert (text column: :unavailable on every resume; jsonb: a
  # Jason.EncodeError raised into the host). Each is stored as safe text and the run ends.
  test "a task or scorer message holding a NUL byte or invalid UTF-8 is stored safely",
       %{cfg: cfg} do
    ds = dataset!(cfg)
    for mode <- ~w(nul bad scorer_nul scorer_bad details), do: add!(ds, cfg, %{"mode" => mode})

    task = fn
      %{"mode" => "nul"} -> HostCode.raise!(ArgumentError, "a\0b")
      %{"mode" => "bad"} -> HostCode.raise!(ArgumentError, <<"c", 0xFF, "d">>)
      %{"mode" => mode} -> {:ok, mode}
    end

    scorer =
      FunScorer.new(
        fun: fn
          _e, "scorer_nul" -> HostCode.raise!(ArgumentError, "e\0f")
          _e, "scorer_bad" -> HostCode.raise!(ArgumentError, <<"g", 0xFE, "h">>)
          _e, "details" -> {:ok, 1.0, %{"why" => <<0xFF>>}}
        end,
        name: "fun"
      )

    assert {:ok, x} = Evals.run(ds.id, task, [scorer], name: "unsafe", config: cfg)
    assert x.finished_at
    assert x.stats == %{run: 5, skipped: 0, errors: 2, timeouts: 0}

    [nul, bad, scorer_nul, scorer_bad, details] = results(x.id)
    assert {nul.status, nul.error} == {:error, "a�b"}
    assert {bad.status, bad.error} == {:error, "c�d"}
    assert scorer_nul.status == :ok
    assert scorer_nul.scores == %{"fun" => %{"error" => "e�f"}}
    assert scorer_bad.scores == %{"fun" => %{"error" => "g�h"}}
    assert details.status == :ok
    assert details.scores == %{"fun" => %{"error" => "scorer details are not JSON-encodable"}}
  end

  # r#4: the jsonb path alone. A scorer's raise message with a NUL byte made Postgres refuse
  # the insert (:unavailable, on every resume); one with invalid UTF-8 made Postgrex's
  # Jason encoding raise past Store.guard, out of run/4.
  test "a scorer raise message with a NUL byte or invalid UTF-8 is stored by run/4",
       %{cfg: cfg} do
    for {message, stored} <- [{"e\0f", "e�f"}, {<<"e", 0xFF, "f">>, "e�f"}] do
      ds = dataset!(cfg)
      add!(ds, cfg, %{"q" => "a"})

      bad =
        FunScorer.new(fun: fn _e, _o -> HostCode.raise!(ArgumentError, message) end, name: "bad")

      assert {:ok, x} = Evals.run(ds.id, &{:ok, &1}, [bad], name: "bad", config: cfg)
      assert [%Result{status: :ok, scores: %{"bad" => %{"error" => ^stored}}}] = results(x.id)
    end
  end

  # r#5: an integer score past the float range raised ArithmeticError outside the scorer
  # guard, so the whole example was stored as :error.
  test "a score that cannot become a float is that scorer's error, not the example's",
       %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"}, %{"value" => %{"q" => "a"}})
    huge = FunScorer.new(fun: fn _e, _o -> {:ok, 10 ** 400, %{}} end, name: "huge")

    assert {:ok, x} = Evals.run(ds.id, &{:ok, &1}, [huge, ExactMatch], name: "big", config: cfg)
    assert x.stats == %{run: 1, skipped: 0, errors: 0, timeouts: 0}
    assert [%Result{status: :ok, scores: scores}] = results(x.id)
    assert %{"error" => "scorer returned a score outside the float range"} = scores["huge"]
    assert scores["exact_match"]["score"] == 1.0
  end

  # TC-1.14.3
  test "a blocked task times out and concurrency is capped", %{cfg: cfg} do
    ds = dataset!(cfg)
    for mode <- ~w(hold hold quick never quick quick), do: add!(ds, cfg, %{"mode" => mode})
    test = self()

    task = fn input ->
      send(test, {:started, self(), input["mode"]})

      case input["mode"] do
        "hold" -> receive(do: (:go -> {:ok, "held"}))
        "never" -> receive(do: (:never_sent -> {:ok, "never"}))
        "quick" -> {:ok, "quick"}
      end
    end

    run =
      Task.async(fn ->
        Evals.run(ds.id, task, [], name: "slow", timeout: 300, concurrency: 2, config: cfg)
      end)

    assert_receive {:started, p1, "hold"}, 1_000
    assert_receive {:started, p2, "hold"}, 1_000
    refute_receive {:started, _, _}, 50
    send(p1, :go)
    send(p2, :go)

    assert {:ok, x} = Task.await(run)
    assert x.stats == %{run: 6, skipped: 0, errors: 0, timeouts: 1}

    rs = results(x.id)
    assert [never] = Enum.filter(rs, &(&1.status == :timeout))
    assert never.output == nil
    assert never.error == "timed out after 300 ms"
    assert Enum.count(rs, &(&1.status == :ok)) == 5
  end

  test "the timeout covers the scorers too", %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"})

    slow =
      FunScorer.new(fun: fn _e, _o -> receive(do: (:never_sent -> {:ok, 1.0, %{}})) end)

    assert {:ok, x} = Evals.run(ds.id, &{:ok, &1}, [slow], name: "s", timeout: 100, config: cfg)
    assert [%Result{status: :timeout, error: "timed out after 100 ms"}] = results(x.id)
  end

  test "concurrency and timeout default to the config", %{cfg: _} do
    cfg = config(eval_timeout_ms: 100, eval_concurrency: 1)
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"})
    task = fn _ -> receive(do: (:never_sent -> {:ok, 1})) end

    assert {:ok, x} = Evals.run(ds.id, task, [], name: "d", config: cfg)
    assert [%Result{error: "timed out after 100 ms"}] = results(x.id)
  end

  # TC-1.14.5
  test "resume fills only missing examples; overlapping runs store one row each", %{cfg: cfg} do
    ds = dataset!(cfg)
    exs = for q <- ~w(a b c d), do: add!(ds, cfg, %{"q" => q})

    {1, [%{id: x2}]} =
      Repo.insert_all(Experiment, [experiment(dataset_id: ds.id, name: "v2")], returning: [:id])

    Repo.insert_all(
      Result,
      for(ex <- Enum.take(exs, 2), do: result(experiment_id: x2, example_id: ex.id))
    )

    counter = :counters.new(1, [])

    counting = fn input ->
      :counters.add(counter, 1, 1)
      {:ok, input["q"]}
    end

    assert {:ok, x} = Evals.run(ds.id, counting, [], name: "v2", config: cfg)
    assert x.id == x2
    assert :counters.get(counter, 1) == 2
    assert x.stats == %{run: 2, skipped: 2, errors: 0, timeouts: 0}
    assert length(results(x2)) == 4

    # A third run finds nothing to do and still sets finished_at.
    assert {:ok, again} = Evals.run(ds.id, counting, [], name: "v2", config: cfg)
    assert again.stats == %{run: 0, skipped: 4, errors: 0, timeouts: 0}
    assert again.started_at == x.started_at
    assert :counters.get(counter, 1) == 2

    v3 = :counters.new(1, [])

    task = fn input ->
      :counters.add(v3, 1, 1)
      {:ok, input["q"]}
    end

    runs =
      [
        Task.async(fn -> Evals.run(ds.id, task, [], name: "v3", config: cfg) end),
        Task.async(fn -> Evals.run(ds.id, task, [], name: "v3", config: cfg) end)
      ]
      |> Task.await_many()

    assert [{:ok, a}, {:ok, b}] = runs
    assert a.id == b.id
    assert [_] = experiments(ds.id, "v3")
    assert length(results(a.id)) == 4
    # Hardening #11 item 33: each example is claimed before it runs, so none runs twice.
    assert :counters.get(v3, 1) == 4
  end

  # Hardening #11 item 33: two runs of one experiment at once ran every pending example
  # each, so each task and judge call was paid twice.
  test "two runs at once split the examples and run each one once", %{cfg: cfg} do
    ds = dataset!(cfg)
    for q <- ~w(a b c d), do: add!(ds, cfg, %{"q" => q})
    test = self()

    task = fn input ->
      send(test, {:started, self(), input["q"]})
      receive(do: (:go -> {:ok, input["q"]}))
    end

    runs =
      for _ <- 1..2 do
        Task.async(fn ->
          Evals.run(ds.id, task, [], name: "split", concurrency: 2, config: cfg)
        end)
      end

    # Both runs hold two examples each before any finishes.
    held =
      for _ <- 1..4 do
        assert_receive {:started, pid, q}, 1_000
        {pid, q}
      end

    assert held |> Enum.map(&elem(&1, 1)) |> Enum.sort() == ~w(a b c d)
    for {pid, _} <- held, do: send(pid, :go)

    assert [{:ok, a}, {:ok, b}] = Task.await_many(runs)
    refute_received {:started, _, _}
    assert a.stats.run + b.stats.run == 4
    assert a.stats.run == 2
    assert length(results(a.id)) == 4
    assert [%{finished_at: %DateTime{}}] = experiments(ds.id, "split")
  end

  # G19: resuming a finished experiment that has missing examples clears finished_at while
  # it runs, so the screen reads Running, and sets it again at the end.
  test "a resumed run clears finished_at while it runs and sets it at the end", %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"})
    t1 = ~U[2026-01-01 10:00:00.000000Z]
    t2 = ~U[2026-01-02 10:00:00.000000Z]
    task = fn input -> {:ok, input["q"]} end

    assert {:ok, first} = Evals.run(ds.id, task, [], name: "r", config: cfg, now: fn -> t1 end)
    assert first.finished_at == t1
    assert [%{finished_at: ^t1}] = experiments(ds.id, "r")

    add!(ds, cfg, %{"q" => "b"})
    test = self()

    during = fn input ->
      [x] = experiments(ds.id, "r")
      send(test, {:during, x.finished_at})
      {:ok, input["q"]}
    end

    assert {:ok, resumed} =
             Evals.run(ds.id, during, [], name: "r", config: cfg, now: fn -> t2 end)

    assert_received {:during, nil}
    assert resumed.finished_at == t2
    assert resumed.stats == %{run: 1, skipped: 1, errors: 0, timeouts: 0}
    assert [%{finished_at: ^t2, started_at: ^t1}] = experiments(ds.id, "r")
  end

  # G19: a run with nothing missing never clears finished_at, so a finished experiment
  # never reads Running for a rerun that stores nothing.
  test "a rerun with nothing to do keeps the experiment finished throughout", %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"})
    t1 = ~U[2026-01-01 10:00:00.000000Z]
    task = fn input -> {:ok, input["q"]} end
    assert {:ok, _} = Evals.run(ds.id, task, [], name: "n", config: cfg, now: fn -> t1 end)

    test = self()

    clock = fn ->
      [x] = experiments(ds.id, "n")
      send(test, {:finished_at, x.finished_at})
      t1
    end

    assert {:ok, again} = Evals.run(ds.id, task, [], name: "n", config: cfg, now: clock)
    assert again.stats.run == 0
    refute_received {:finished_at, nil}
  end

  # G19 (overlap): a run that ends while an overlapping run is still filling a result
  # leaves finished_at nil; the run that stores the last missing result sets it.
  test "finished_at waits for every example across overlapping runs", %{cfg: cfg} do
    ds = dataset!(cfg)
    add!(ds, cfg, %{"q" => "a"})
    t1 = ~U[2026-01-01 10:00:00.000000Z]
    t2 = ~U[2026-01-02 10:00:00.000000Z]
    t3 = ~U[2026-01-03 10:00:00.000000Z]
    plain = fn input -> {:ok, input["q"]} end
    assert {:ok, _} = Evals.run(ds.id, plain, [], name: "o", config: cfg, now: fn -> t1 end)

    test = self()

    # Each task reports itself and waits for :go, so the test decides the order of ends.
    blocking = fn tag ->
      fn input ->
        send(test, {tag, input["q"], self()})

        receive do
          :go -> {:ok, input["q"]}
        after
          5_000 -> {:error, :no_go}
        end
      end
    end

    add!(ds, cfg, %{"q" => "y"})

    short =
      Task.async(fn ->
        Evals.run(ds.id, blocking.(:short), [], name: "o", config: cfg, now: fn -> t2 end)
      end)

    # The short run has read its page ([y]); z arrives after it, so only the long run has it.
    assert_receive {:short, "y", short_y}, 1_000
    add!(ds, cfg, %{"q" => "z"})

    long =
      Task.async(fn ->
        Evals.run(ds.id, blocking.(:long), [], name: "o", config: cfg, now: fn -> t3 end)
      end)

    # y is claimed by the short run (hardening #11 item 33), so the long run runs only z.
    assert_receive {:long, "z", long_z}, 1_000
    refute_received {:long, "y", _}

    send(short_y, :go)
    assert {:ok, ended_first} = Task.await(short)
    assert ended_first.finished_at == nil
    assert [%{finished_at: nil}] = experiments(ds.id, "o")

    send(long_z, :go)
    assert {:ok, ended_last} = Task.await(long)
    assert ended_last.finished_at == t3
    assert [%{finished_at: ^t3}] = experiments(ds.id, "o")
    assert length(results(ended_last.id)) == 3
  end

  test "examples are read in keyset pages", %{cfg: cfg} do
    ds = dataset!(cfg)
    for q <- ~w(a b c d e), do: add!(ds, cfg, %{"q" => q})

    assert {:ok, x} = Evals.run(ds.id, &{:ok, &1["q"]}, [], name: "p", page_size: 2, config: cfg)
    assert x.stats.run == 5
    assert length(results(x.id)) == 5
  end

  # TC-1.14.7
  test "each stored result emits [:cupel, :eval, :example] after its row is written",
       %{cfg: cfg} do
    ds = dataset!(cfg)
    exs = for q <- ~w(a b), do: add!(ds, cfg, %{"q" => q})
    test = self()
    handler = "eval-#{System.unique_integer([:positive])}"
    name = cfg.name

    :telemetry.attach(
      handler,
      [:cupel, :eval, :example],
      fn _event, measurements, meta, _ ->
        if meta.name == name and meta.example_id in Enum.map(exs, & &1.id) do
          row =
            Repo.get_by(Result, experiment_id: meta.experiment_id, example_id: meta.example_id)

          send(test, {:event, measurements, meta, row})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, x} = Evals.run(ds.id, &{:ok, &1["q"]}, [], name: "tel", config: cfg)

    for ex <- exs do
      assert_received {:event, %{duration_us: d}, meta, %Result{} = row}
      assert is_integer(d)
      assert meta.experiment_id == x.id
      assert meta.status == :ok
      assert row.example_id == meta.example_id
      assert ex.id in Enum.map(exs, & &1.id)
    end

    refute_received {:event, _, _, _}
  end

  describe "run/4 refusals" do
    test "a missing name, a missing dataset or bad scorers write nothing", %{cfg: cfg} do
      ds = dataset!(cfg)
      add!(ds, cfg, %{"q" => "a"})
      task = &{:ok, &1}

      assert {:error, {:invalid_option, :name}} = Evals.run(ds.id, task, [], config: cfg)

      assert {:error, {:invalid_option, :name}} =
               Evals.run(ds.id, task, [], name: "", config: cfg)

      assert {:error, {:invalid_option, :name}} =
               Evals.run(ds.id, task, [], name: <<0>>, config: cfg)

      assert {:error, {:invalid_option, :metadata}} =
               Evals.run(ds.id, task, [], name: "m", metadata: %{"p" => self()}, config: cfg)

      assert {:error, {:invalid_option, :task_version}} =
               Evals.run(ds.id, task, [], name: "m", task_version: 2, config: cfg)

      assert {:error, {:invalid_option, :scorers}} =
               Evals.run(ds.id, task, [NotAScorer], name: "m", config: cfg)

      # Two scorers with one name would overwrite each other's score.
      assert {:error, {:invalid_option, :scorers}} =
               Evals.run(ds.id, task, [ExactMatch, ExactMatch], name: "m", config: cfg)

      assert {:error, {:invalid_option, :scorers}} =
               Evals.run(
                 ds.id,
                 task,
                 [{ExactMatch, name: "x"}, {Cupel.Scorers.Contains, name: "x"}],
                 name: "m",
                 config: cfg
               )

      fun_scorer = FunScorer.new(fun: fn _e, _o -> {:ok, 1.0, %{}} end)

      assert {:error, {:invalid_option, :scorers}} =
               Evals.run(ds.id, task, [fun_scorer, fun_scorer], name: "m", config: cfg)

      assert {:error, {:invalid_option, :task}} =
               Evals.run(ds.id, :nope, [], name: "m", config: cfg)

      assert {:error, :not_found} = Evals.run(999_999_999, task, [], name: "m", config: cfg)

      assert {:error, :not_found} =
               Evals.run(ds.id, task, [], name: "m", scopes: ["t1"], config: cfg)

      assert Repo.aggregate(Experiment, :count) == 0
    end

    test "a lost database is :unavailable, a slow one :timeout, no instance :not_started" do
      task = &{:ok, &1}

      assert {:error, :unavailable} =
               Evals.run(1, task, [], name: "m", config: config(repo: Cupel.Test.FailingRepo))

      assert {:error, :timeout} =
               Evals.run(1, task, [], name: "m", config: config(repo: Cupel.Test.TimeoutRepo))

      assert {:error, :not_started} = Evals.run(1, task, [], name: "m")
    end

    test "a database failure while storing results ends the run with finished_at nil",
         %{cfg: cfg} do
      ds = dataset!(cfg)
      add!(ds, cfg, %{"q" => "a"})
      broken = config(repo: Cupel.EvalsTest.InsertFailsRepo)

      test = self()

      task = fn input ->
        send(test, {:ran, input["q"]})
        {:ok, input}
      end

      assert {:error, :unavailable} = Evals.run(ds.id, task, [], name: "f", config: broken)
      assert_received {:ran, "a"}
      assert [%Experiment{finished_at: nil}] = experiments(ds.id, "f")
      assert Repo.aggregate(Result, :count) == 0

      # The failed run's claim ended with it (hardening #11 item 33), so the next run
      # resumes the example.
      assert {:ok, %{finished_at: %DateTime{}}} =
               Evals.run(ds.id, task, [], name: "f", config: cfg)

      assert_received {:ran, "a"}
    end

    # Hardening #11 item 33: a run that cannot open its claims connection runs nothing.
    test "a run whose claims cannot be taken is :unavailable and runs no example",
         %{cfg: cfg} do
      ds = dataset!(cfg)
      add!(ds, cfg, %{"q" => "a"})
      test = self()

      task = fn input ->
        send(test, {:ran, input["q"]})
        {:ok, input}
      end

      no_claims = config(repo: Cupel.EvalsTest.NoConfigRepo)

      assert {:error, :unavailable} = Evals.run(ds.id, task, [], name: "n", config: no_claims)
      refute_received {:ran, _}
      assert Repo.aggregate(Result, :count) == 0
    end
  end

  # Delegates everything to Cupel.Test.Repo but has no config/0, so the run cannot open
  # its claims connection.
  defmodule NoConfigRepo do
    @moduledoc false
    alias Cupel.Test.Repo
    @spec one(term(), keyword()) :: term()
    def one(q, o), do: Repo.one(q, o)
    @spec all(term(), keyword()) :: term()
    def all(q, o), do: Repo.all(q, o)
    @spec exists?(term(), keyword()) :: boolean()
    def exists?(q, o), do: Repo.exists?(q, o)
    @spec update_all(term(), keyword(), keyword()) :: term()
    def update_all(q, u, o), do: Repo.update_all(q, u, o)
    @spec insert_all(term(), list(), keyword()) :: term()
    def insert_all(s, rows, o), do: Repo.insert_all(s, rows, o)
  end

  # Delegates everything to Cupel.Test.Repo but refuses to store a result.
  defmodule InsertFailsRepo do
    @moduledoc false
    alias Cupel.Result
    alias Cupel.Test.{Repo, RepoErrors}
    @spec one(term(), keyword()) :: term()
    def one(q, o), do: Repo.one(q, o)
    @spec all(term(), keyword()) :: term()
    def all(q, o), do: Repo.all(q, o)
    @spec exists?(term(), keyword()) :: boolean()
    def exists?(q, o), do: Repo.exists?(q, o)
    @spec update_all(term(), keyword(), keyword()) :: term()
    def update_all(q, u, o), do: Repo.update_all(q, u, o)
    @spec config() :: keyword()
    def config, do: Repo.config()

    @spec insert_all(term(), list(), keyword()) :: term()
    def insert_all(Result, _rows, _o), do: raise(RepoErrors.unavailable())
    def insert_all(s, rows, o), do: Repo.insert_all(s, rows, o)
  end

  describe "summary/2" do
    test "counts examples, done, errors, timeouts and the mean per scorer", %{cfg: cfg} do
      ds = dataset!(cfg, scope: "t1")
      for q <- ~w(a b c d), do: add!(ds, cfg, %{"q" => q}, %{"value" => "a"})

      task = fn
        %{"q" => "d"} -> {:error, :nope}
        %{"q" => q} -> {:ok, q}
      end

      {:ok, x} =
        Evals.run(ds.id, task, [ExactMatch, {ExactMatch, name: "again"}], name: "s", config: cfg)

      assert {:ok, summary} = Evals.summary(x.id, config: cfg)
      assert summary.examples == 4
      assert summary.done == 4
      assert summary.errors == 1
      assert summary.timeouts == 0
      assert {mean, 3} = summary.means["exact_match"]
      assert_in_delta mean, 1 / 3, 1.0e-9
      assert {_, 3} = summary.means["again"]

      assert {:ok, _} = Evals.summary(x.id, config: cfg, scopes: ["t1"])
      assert {:error, :not_found} = Evals.summary(x.id, config: cfg, scopes: ["t2"])
      assert {:error, :not_found} = Evals.summary(x.id, config: cfg, scopes: [])
      assert {:error, :not_found} = Evals.summary(999_999_999, config: cfg)
      assert {:error, :not_found} = Evals.summary("1", config: cfg)
    end

    test "an experiment with no results has empty means", %{cfg: cfg} do
      ds = dataset!(cfg)
      add!(ds, cfg, %{"q" => "a"})

      {1, [%{id: id}]} =
        Repo.insert_all(Experiment, [experiment(dataset_id: ds.id)], returning: [:id])

      assert {:ok, %{examples: 1, done: 0, errors: 0, timeouts: 0, means: means}} =
               Evals.summary(id, config: cfg)

      assert means == %{}
    end

    test "a database failure is tagged" do
      assert {:error, :unavailable} =
               Evals.summary(1, config: config(repo: Cupel.Test.FailingRepo))

      assert {:error, :timeout} = Evals.summary(1, config: config(repo: Cupel.Test.TimeoutRepo))
    end
  end
end
