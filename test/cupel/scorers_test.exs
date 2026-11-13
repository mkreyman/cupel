defmodule Cupel.ScorersTest do
  use ExUnit.Case, async: true

  alias Cupel.Evals
  alias Cupel.Example
  alias Cupel.Scorer
  alias Cupel.Scorers.{Contains, ExactMatch, JsonMatch, Judge}
  alias Cupel.Span

  defmodule Half do
    @moduledoc false
    @behaviour Cupel.Scorer
    @impl true
    def name(_opts), do: "half"
    @impl true
    def score(_example, _output, _opts), do: {:ok, 0.5, %{"r" => 1}}
  end

  defmodule Bool do
    @moduledoc false
    @behaviour Cupel.Scorer
    @impl true
    def name(_opts), do: "bool"
    @impl true
    def score(_example, _output, _opts), do: {:ok, false, %{}}
  end

  defmodule Err do
    @moduledoc false
    @behaviour Cupel.Scorer
    @impl true
    def name(_opts), do: "err"
    @impl true
    def score(_example, _output, _opts), do: {:error, :no_answer}
  end

  defmodule Boom do
    @moduledoc false
    @behaviour Cupel.Scorer
    @impl true
    def name(_opts), do: "boom"
    @impl true
    def score(_example, _output, _opts), do: raise("scorer exploded")
  end

  defmodule Odd do
    @moduledoc false
    @behaviour Cupel.Scorer
    @impl true
    def score(_example, _output, opts) do
      case Keyword.fetch!(opts, :reply) do
        fun when is_function(fun, 0) -> fun.()
        reply -> reply
      end
    end
  end

  defp example(expected), do: %Example{input: %{}, expected: expected, metadata: %{}}

  # TC-1.14.4
  describe "Cupel.Evals.score_example/3" do
    test "stores a number, a boolean as 1.0/0.0, an error and a raise" do
      {:ok, scores} = Evals.score_example(example(%{}), "out", [Half, Bool, Err, Boom])

      assert scores["half"] == %{"score" => 0.5, "details" => %{"r" => 1}}
      assert scores["bool"] == %{"score" => 0.0, "details" => %{}}
      assert scores["err"] == %{"error" => ":no_answer"}
      assert %{"error" => message} = scores["boom"]
      # score_example/3 runs with no instance, so no host app: the message is withheld
      # (hardening #12 review 1).
      assert message == "(message withheld, raised in Cupel.ScorersTest.Boom.score/3)"
      assert map_size(scores) == 4
    end

    test "true is 1.0, an integer becomes a float, and a bad reply is an error" do
      {:ok, scores} =
        Evals.score_example(example(%{}), "out", [
          {Odd, name: "t", reply: {:ok, true, %{}}},
          {Odd, name: "i", reply: {:ok, 1, %{}}},
          {Odd, name: "bad", reply: :nope},
          {Odd, name: "details", reply: {:ok, 1.0, %{"p" => self()}}},
          {Odd, name: "nan", reply: {:ok, "high", %{}}}
        ])

      assert scores["t"]["score"] == 1.0
      assert scores["i"]["score"] === 1.0
      assert %{"error" => _} = scores["bad"]
      assert %{"error" => _} = scores["details"]
      assert %{"error" => _} = scores["nan"]
    end

    test "an exit or a throw in a scorer is an error too" do
      {:ok, scores} =
        Evals.score_example(example(%{}), "out", [
          {Odd, name: "exit", reply: fn -> exit(:gone) end},
          {Odd, name: "throw", reply: fn -> throw(:thrown) end}
        ])

      assert scores["exit"] == %{"error" => ":gone"}
      assert scores["throw"] == %{"error" => ":thrown"}
    end

    # r#5: score / 1 on an integer past the float range raised from score_example/3.
    test "a score past the float range is that scorer's error and never raises" do
      {:ok, scores} =
        Evals.score_example(example(%{}), "out", [
          {Odd, name: "huge", reply: {:ok, 10 ** 400, %{}}},
          {Odd, name: "neg", reply: {:ok, -(10 ** 400), %{}}},
          Half
        ])

      assert scores["huge"] == %{"error" => "scorer returned a score outside the float range"}
      assert scores["neg"] == %{"error" => "scorer returned a score outside the float range"}
      assert scores["half"]["score"] == 0.5
    end

    # r#4: every error string stored in the jsonb scores is valid UTF-8 without NUL.
    test "error text from a raise, a reply or an exit is made safe for jsonb" do
      {:ok, scores} =
        Evals.score_example(example(%{}), "out", [
          {Odd, name: "nul", reply: fn -> raise ArgumentError, "a\0b" end},
          {Odd, name: "bad", reply: fn -> raise ArgumentError, <<"c", 0xFF>> end},
          {Odd, name: "err", reply: {:error, "x\0y"}},
          {Odd, name: "details", reply: {:ok, 1.0, %{"r" => <<0xFF>>}}}
        ])

      # With no host app a raise's message is withheld, so its bytes never arrive here;
      # Cupel.EvalsTest covers a host app's message with a NUL byte through run/4.
      assert scores["nul"]["error"] =~ "(message withheld, raised in "
      assert scores["bad"]["error"] =~ "(message withheld, raised in "
      assert scores["err"] == %{"error" => "x�y"}
      assert scores["details"] == %{"error" => "scorer details are not JSON-encodable"}

      for {_name, %{"error" => message}} <- scores do
        assert Span.text?(message)
        assert {:ok, _} = Jason.encode(message)
      end
    end

    test "refuses two scorers of one name instead of letting the last one win" do
      for scorers <- [
            [Half, Half],
            [{Half, name: "x"}, {Bool, name: "x"}],
            [ExactMatch, {Half, name: "exact_match"}]
          ] do
        assert Evals.score_example(example(%{}), "out", scorers) ==
                 {:error, {:invalid_option, :scorers}}
      end
    end

    test "refuses an entry that is not a scorer instead of raising" do
      for scorers <- [["x"], [NotLoaded.Anywhere], :nope, [{Half, :x}]] do
        assert Evals.score_example(example(%{}), "out", scorers) ==
                 {:error, {:invalid_option, :scorers}}
      end
    end
  end

  describe "Cupel.Scorer.name/1" do
    test "opts[:name], then the module's name/1, then the underscored last segment" do
      assert Scorer.name(ExactMatch) == "exact_match"
      assert Scorer.name({JsonMatch, []}) == "json_match"
      assert Scorer.name({ExactMatch, name: "exact"}) == "exact"
      assert Scorer.name(Half) == "half"
      assert Scorer.name({Half, name: "other"}) == "other"
      assert Scorer.name(Odd) == "odd"
      assert Scorer.name(:my_erlang_scorer) == "my_erlang_scorer"
    end
  end

  # TC-1.14.6
  describe "built-in scorers" do
    test "ExactMatch compares unwrapped values" do
      assert {:ok, true, %{}} = ExactMatch.score(example(%{"value" => "yes"}), "yes", [])
      assert {:ok, false, %{}} = ExactMatch.score(example(%{"value" => "yes"}), "no", [])
      assert {:ok, true, %{}} = ExactMatch.score(example(%{"a" => 1}), %{"a" => 1}, [])

      assert {:ok, true, %{}} =
               ExactMatch.score(example(%{"value" => [1]}), %{"value" => [1]}, [])
    end

    test "Contains is case-insensitive unless asked" do
      ex = example(%{"value" => "ticket created"})
      assert {:ok, true, %{}} = Contains.score(ex, "Ticket CREATED", [])
      assert {:ok, false, %{}} = Contains.score(ex, "Ticket CREATED", case_sensitive: true)
      assert {:ok, true, %{}} = Contains.score(ex, "a ticket created!", case_sensitive: true)
      assert {:ok, false, %{}} = Contains.score(ex, "nothing", [])
      assert {:ok, false, %{"error" => _}} = Contains.score(ex, 42, [])
      assert {:ok, false, %{"error" => _}} = Contains.score(example(%{"a" => 1}), "x", [])
    end

    test "JsonMatch scores the fraction of matching keys" do
      ex = example(%{"tool" => "create_ticket", "id" => 1})

      assert {:ok, 0.5, %{"mismatched" => ["id"]}} =
               JsonMatch.score(ex, ~s({"tool":"create_ticket","id":2}), keys: ["tool", "id"])

      assert {:ok, 1.0, %{"mismatched" => []}} =
               JsonMatch.score(ex, %{"tool" => "create_ticket", "id" => 1}, [])

      # Atom keys in the task's output compare as their strings.
      assert {:ok, 1.0, _} = JsonMatch.score(ex, %{tool: "create_ticket", id: 1}, [])

      # Default keys are every expected key, sorted.
      assert {:ok, +0.0, %{"mismatched" => ["id", "tool"]}} = JsonMatch.score(ex, %{}, [])

      assert {:ok, +0.0, %{"mismatched" => ["id", "tool"], "error" => "output is not JSON"}} =
               JsonMatch.score(ex, "not json", [])

      assert {:ok, +0.0, %{"error" => "output is not a JSON object"}} =
               JsonMatch.score(ex, "[1]", [])

      assert {:error, _} = JsonMatch.score(example(%{"value" => "x"}), %{}, [])
      assert {:ok, 1.0, %{"mismatched" => []}} = JsonMatch.score(ex, %{}, keys: [])
    end

    # r#4: a judge reason holding an escaped NUL ("\u0000") decodes to a NUL byte, which
    # jsonb refuses; it is stored with the byte replaced, keeping the judge's score.
    test "Judge stores a reason with a NUL byte made safe, keeping the score" do
      judge =
        Judge.new(
          judge_fn: fn _prompt -> {:ok, ~s({"score": 0.5, "reason": "a\\u0000b"})} end,
          rubric: "{{output}}"
        )

      assert {:ok, %{"judge" => %{"score" => 0.5, "details" => %{"reason" => "a�b"}}}} =
               Evals.score_example(example(%{}), "out", [judge])
    end
  end
end
