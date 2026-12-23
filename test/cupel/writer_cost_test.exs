defmodule Cupel.WriterCostTest do
  use Cupel.DataCase, async: true

  import Ecto.Query, only: [from: 2]
  import Cupel.Test.LogCapture

  alias Cupel.Cost
  alias Cupel.Writer
  alias Ecto.Adapters.SQL.Sandbox

  # TC-1.8.7
  test "the writer prices a batch and warns once per unpriced model" do
    name = unique_name()
    writer = Module.concat(name, "Writer")
    task_sup = Module.concat(name, "TaskSupervisor")
    cfg = config(name: name, prices: %{"claude-x" => %{input: "3", output: "15"}})

    start_supervised!({Task.Supervisor, name: task_sup})
    start_supervised!({Writer, config: cfg, name: writer, task_supervisor: task_sup})
    Sandbox.allow(Repo, self(), Process.whereis(writer))

    other = "other-#{System.unique_integer([:positive])}"
    priced = span(%{model: "claude-x", input_tokens: 1000, output_tokens: 1000, cost: nil})
    unpriced = for _ <- 1..1_000, do: span(%{model: other, input_tokens: 10, cost: nil})

    log =
      capture_log(fn ->
        Enum.each(
          unpriced ++ [priced],
          &Writer.enqueue(&1, server: writer, config: cfg, max_queue: 5_000)
        )

        assert Writer.flush(writer, 30_000) == :ok
      end)

    assert Repo.aggregate(
             from(s in Cupel.Span, where: s.model == ^other and is_nil(s.cost)),
             :count
           ) ==
             1_000

    stored = Repo.get_by!(Cupel.Span, span_id: priced.span_id)
    assert Decimal.equal?(stored.cost, Cost.compute(priced, cfg.prices))
    assert Decimal.equal?(stored.cost, Decimal.new("0.018"))

    assert length(String.split(log, "No price for model #{inspect(other)}: cost is blank.")) ==
             2
  end

  test "pricing runs after redaction and a retried batch keeps its cost" do
    name = unique_name()
    writer = Module.concat(name, "Writer")
    task_sup = Module.concat(name, "TaskSupervisor")
    test = self()

    cfg =
      config(
        name: name,
        prices: %{"claude-x" => %{input: 1, output: 1}},
        redactors: [{Cupel.Redactor.DropKeys, keys: ["secret"]}],
        writer_batch_size: 1
      )

    agent = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :attempts))

    insert = fn spans, _ ->
      attempt = Agent.get_and_update(agent, &{&1, &1 + 1})
      send(test, {:attempt, spans})
      if attempt == 0, do: {:error, :unavailable}, else: {:ok, %{inserted: 1, invalid: 0}}
    end

    start_supervised!({Task.Supervisor, name: task_sup})

    start_supervised!(
      {Writer,
       config: cfg,
       name: writer,
       task_supervisor: task_sup,
       insert_fun: insert,
       send_after: fn pid, msg, _ ->
         send(test, {:timer, pid, msg})
         make_ref()
       end}
    )

    Writer.enqueue(
      span(%{
        model: "claude-x",
        input_tokens: 500_000,
        output_tokens: 500_000,
        input: %{"secret" => 1}
      }),
      server: writer,
      config: cfg
    )

    # The insert runs in a task; under a loaded full suite it was seen to start later than
    # assert_receive's default 100 ms (2 of 7 full runs, never in isolation).
    assert_receive {:attempt, [first]}, 1_000
    # Fire the retry the writer itself scheduled after the failed insert, so the retry
    # never races the writer's handling of that failure.
    assert_receive {:timer, pid, {:retry, _} = retry}, 1_000
    send(pid, retry)
    assert_receive {:attempt, [second]}, 1_000
    assert Decimal.equal?(first.cost, Decimal.new(1))
    assert first.cost == second.cost
    assert first.input == %{}
  end
end
