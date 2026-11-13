defmodule Cupel.Scorers.JudgeTest do
  use Cupel.DataCase, async: true

  import Ecto.Query

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Example
  alias Cupel.Result
  alias Cupel.Scorers.Judge

  @format ~s(Answer with one JSON object and nothing else: {"score": <a number from 0 to 1>, "reason": "<one sentence>"})
  @fixtures Path.expand("../../fixtures/judge", __DIR__)

  defmodule TestJudge do
    @moduledoc false
    @spec ok(String.t()) :: {:ok, String.t()}
    def ok(_prompt), do: {:ok, ~s({"score": 1, "reason": "ok"})}
  end

  defp judged(input \\ %{"q" => "make a ticket"}, expected \\ %{"value" => "Ticket created"}),
    do: %Example{input: input, expected: expected, metadata: %{}}

  defp opts(judge_fn, extra \\ []) do
    {Judge, opts} = Judge.new([judge_fn: judge_fn, rubric: "r"] ++ extra)
    opts
  end

  defp answering(text), do: opts(fn _prompt -> {:ok, text} end)

  defp recorded(name), do: answering(File.read!(Path.join(@fixtures, name <> ".txt")))

  # TC-1.15.1
  describe "new/1" do
    test "returns {Judge, opts} for a 1-arity judge_fn and a string rubric" do
      assert {Judge, opts} = Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r")
      assert opts[:rubric] == "r"
      assert opts[:timeout] == 30_000
      assert is_function(opts[:judge_fn], 1)
    end

    test "names the missing or invalid option" do
      fun_message = "Cupel.Scorers.Judge needs :judge_fn, a function of one argument"
      rubric_message = "Cupel.Scorers.Judge needs :rubric, a string"

      assert_raise ArgumentError, fun_message, fn -> Judge.new(rubric: "r") end

      assert_raise ArgumentError, fun_message, fn ->
        Judge.new(judge_fn: fn a, b -> {a, b} end, rubric: "r")
      end

      assert_raise ArgumentError, rubric_message, fn ->
        Judge.new(judge_fn: &TestJudge.ok/1, rubric: :r)
      end

      assert_raise ArgumentError, rubric_message, fn -> Judge.new(judge_fn: &TestJudge.ok/1) end

      assert_raise ArgumentError, ~r/:timeout/, fn ->
        Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r", timeout: 0)
      end

      assert_raise ArgumentError, ~r/:name/, fn ->
        Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r", name: :helpful)
      end

      assert_raise ArgumentError, ~r/:rubrik/, fn ->
        Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r", rubrik: "x")
      end

      assert_raise ArgumentError, ~r/keyword list/, fn ->
        Judge.new(Process.get(:not_set, :nope))
      end
    end

    test "is named opts[:name] or \"judge\"" do
      assert Cupel.Scorer.name(Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r")) == "judge"

      assert Cupel.Scorer.name(Judge.new(judge_fn: &TestJudge.ok/1, rubric: "r", name: "helpful")) ==
               "helpful"
    end
  end

  # TC-1.15.2
  describe "the prompt" do
    test "substitutes JSON of the unwrapped values in one pass, then the format line" do
      test = self()

      judge_fn = fn prompt ->
        send(test, {:prompt, prompt})
        {:ok, ~s({"score":1,"reason":"ok"})}
      end

      {Judge, opts} =
        Judge.new(
          judge_fn: judge_fn,
          rubric: "In: {{input}}\nWant: {{expected}}\nGot: {{output}}\nAgain: {{input}} {{other}}"
        )

      assert {:ok, 1.0, _} = Judge.score(judged(), "says {{expected}}", opts)
      assert_receive {:prompt, p}

      assert p ==
               ~s(In: {"q":"make a ticket"}\nWant: "Ticket created"\nGot: "says {{expected}}"\n) <>
                 ~s(Again: {"q":"make a ticket"} {{other}}\n\n) <> @format

      copied = judged(%{"value" => [%{"role" => "user", "content" => "hi"}]})
      assert {:ok, _, _} = Judge.score(copied, %{"value" => "hello"}, opts)
      assert_receive {:prompt, p2}
      assert p2 =~ ~s(In: [{"content":"hi","role":"user"}])
      assert p2 =~ ~s(Got: "hello")
      refute p2 =~ ~s("value")
    end

    test "an output Jason cannot encode is rendered with inspect" do
      test = self()

      judge_fn = fn prompt ->
        send(test, {:prompt, prompt})
        {:ok, ~s({"score":0,"reason":"no"})}
      end

      {Judge, opts} = Judge.new(judge_fn: judge_fn, rubric: "Got: {{output}}")
      pid = self()
      assert {:ok, +0.0, _} = Judge.score(judged(), {:tuple, pid}, opts)
      assert_receive {:prompt, "Got: {:tuple, #PID<" <> _}
    end

    test "calls judge_fn exactly once" do
      counter = :counters.new(1, [])

      judge_fn = fn _ ->
        :counters.add(counter, 1, 1)
        {:ok, ~s({"score":1})}
      end

      assert {:ok, 1.0, %{"reason" => ""}} = Judge.score(judged(), "x", opts(judge_fn))
      assert :counters.get(counter, 1) == 1
    end
  end

  # TC-1.15.3
  test "parses bare, fenced, chatty and integer-score answers" do
    assert Judge.score(judged(), "x", recorded("bare")) == {:ok, 0.8, %{"reason" => "close"}}

    assert Judge.score(judged(), "x", recorded("fenced")) ==
             {:ok, 0.25, %{"reason" => "misses the ticket number"}}

    assert Judge.score(judged(), "x", recorded("chatty")) ==
             {:ok, 0.5, %{"reason" => "partly right"}}

    assert Judge.score(judged(), "x", recorded("integer")) == {:ok, 1.0, %{"reason" => "exact"}}

    assert Judge.score(judged(), "x", answering(~s({"score": 0, "reason": 7}))) ==
             {:ok, 0.0, %{"reason" => ""}}
  end

  # TC-1.15.4
  test "unparseable answers" do
    for answer <- [
          "Looks good to me",
          "{score: 0.5}",
          ~s({"reason":"x"}),
          ~s({"score":"high"}),
          ~s({"score":1.5}),
          ~s({"score":-0.1}),
          "} {"
        ] do
      assert Judge.score(judged(), "x", answering(answer)) == {:error, :unparseable_judgement},
             "answer: #{answer}"
    end
  end

  # TC-1.15.5
  test "judge_fn errors and bad returns" do
    assert Judge.score(judged(), "x", opts(fn _ -> {:error, :rate_limited} end)) ==
             {:error, {:judge_failed, :rate_limited}}

    assert Judge.score(judged(), "x", opts(fn _ -> :ok end)) ==
             {:error, {:bad_judge_return, ":ok"}}

    assert Judge.score(judged(), "x", opts(fn _ -> {:ok, 42} end)) ==
             {:error, {:bad_judge_return, "{:ok, 42}"}}

    assert Judge.score(judged(), "x", opts(fn _ -> {:raised, "x"} end)) ==
             {:error, {:bad_judge_return, ~s({:raised, "x"})}}
  end

  # TC-1.15.6
  test "a judge that never answers is killed and times out" do
    test = self()

    judge_fn = fn _ ->
      send(test, {:judging, self()})
      receive(do: (:never -> :ok))
    end

    assert Judge.score(judged(), "x", opts(judge_fn, timeout: 50)) == {:error, :judge_timeout}
    assert_receive {:judging, pid}
    refute Process.alive?(pid)
    refute_received {_ref, _}
  end

  # TC-1.15.8
  describe "a judge_fn that raises, throws or exits" do
    test "becomes {:judge_raised, message} and the caller lives on" do
      assert Judge.score(judged(), "x", opts(fn _ -> raise "client down" end)) ==
               {:error, {:judge_raised, "client down"}}

      assert Judge.score(judged(), "x", opts(fn _ -> throw(:x) end)) ==
               {:error, {:judge_raised, "** (throw) :x"}}

      assert Judge.score(judged(), "x", opts(fn _ -> exit(:gone) end)) ==
               {:error, {:judge_raised, "** (exit) :gone"}}

      assert Process.alive?(self())
    end

    test "in an eval run the result stays ok and the judge entry is an error" do
      cfg = config([])
      {:ok, ds} = Datasets.create_dataset(dataset(), config: cfg)
      {:ok, ex} = Datasets.add_example(ds, example_attrs(), config: cfg)

      judge = Judge.new(judge_fn: fn _ -> raise "client down" end, rubric: "r", name: "helpful")

      assert {:ok, x} =
               Evals.run(ds.id, fn _ -> {:ok, "reply"} end, [judge], name: "jr", config: cfg)

      [result] = Repo.all(from(r in Result, where: r.experiment_id == ^x.id))
      assert result.example_id == ex.id
      assert result.status == :ok
      assert result.output == %{"value" => "reply"}
      # A non-string error reason is stored as its shape (hardening #11 item 2).
      assert result.scores["helpful"] == %{"error" => "{:judge_raised, <binary>}"}
    end
  end

  defp example_attrs, do: Cupel.Fixtures.example()
end
