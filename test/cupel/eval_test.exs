defmodule Cupel.EvalTest do
  use ExUnit.Case, async: true

  defp compile(body) do
    mod = "Cupel.EvalTest.M#{System.unique_integer([:positive])}"
    [{module, _}] = Code.compile_string("defmodule #{mod} do\n#{body}\nend")
    module
  end

  defp refuse(use_line) do
    assert_raise CompileError, fn -> compile(use_line <> "\ndef task(i), do: {:ok, i}") end
  end

  describe "use Cupel.Eval" do
    test "generates dataset/0, scorers/0 and task_version/0" do
      m =
        compile("""
        use Cupel.Eval,
          dataset: {"acme", "tickets"},
          scorers: [Cupel.Scorers.ExactMatch, {Cupel.Scorers.Contains, case_sensitive: true}],
          task_version: "v2"

        @impl Cupel.Eval
        def task(input), do: {:ok, input}
        """)

      assert m.dataset() == {"acme", "tickets"}

      assert m.scorers() == [
               Cupel.Scorers.ExactMatch,
               {Cupel.Scorers.Contains, [case_sensitive: true]}
             ]

      assert m.task_version() == "v2"
      assert m.task(%{"a" => 1}) == {:ok, %{"a" => 1}}
      assert Cupel.Eval.default_name(m) == inspect(m) <> "@v2"
    end

    test "a bare dataset name is the nil scope, and task_version defaults to nil" do
      m =
        compile("""
        use Cupel.Eval, dataset: "tickets", scorers: []
        def task(input), do: {:ok, input}
        """)

      assert m.dataset() == {nil, "tickets"}
      assert m.task_version() == nil
      assert Cupel.Eval.default_name(m) == inspect(m)
    end

    test "a remote-call scorer is evaluated each time scorers/0 runs" do
      m =
        compile("""
        use Cupel.Eval,
          dataset: "d",
          scorers: [Cupel.Test.FunScorer.new(fun: fn _e, _o -> {:ok, 1.0, %{}} end)]
        def task(input), do: {:ok, input}
        """)

      assert [{Cupel.Test.FunScorer, [fun: fun]}] = m.scorers()
      assert is_function(fun, 2)
    end

    test "refuses a bad option at compile time, naming it" do
      for line <- [
            ~s(use Cupel.Eval, scorers: []),
            ~s(use Cupel.Eval, dataset: "d"),
            ~s(use Cupel.Eval, dataset: 1, scorers: []),
            ~s(use Cupel.Eval, dataset: {1, "d"}, scorers: []),
            ~s(use Cupel.Eval, dataset: "", scorers: []),
            ~s(use Cupel.Eval, dataset: "d", scorers: :x),
            ~s(use Cupel.Eval, dataset: "d", scorers: ["x"]),
            ~s(use Cupel.Eval, dataset: "d", scorers: [{Mod, :x}]),
            ~s(use Cupel.Eval, dataset: "d", scorers: [], task_version: 2),
            ~s(use Cupel.Eval, dataset: "d", scorers: [], other: 1)
          ] do
        refuse(line)
      end

      error = refuse(~s(use Cupel.Eval, dataset: "d", scorers: [], other: 1))
      assert Exception.message(error) =~ ":other"
      error = refuse(~s(use Cupel.Eval, dataset: 1, scorers: []))
      assert Exception.message(error) =~ ":dataset"
    end

    test "refuses two scorers with the same name, the scores map being keyed by name" do
      for scorers <- [
            "[Cupel.Scorers.ExactMatch, Cupel.Scorers.ExactMatch]",
            "[Cupel.Scorers.ExactMatch, {Cupel.Scorers.ExactMatch, case_sensitive: true}]",
            ~s([{Cupel.Scorers.ExactMatch, name: "a"}, {Cupel.Scorers.Contains, name: "a"}]),
            ~s([Cupel.Scorers.Contains, {Cupel.Scorers.ExactMatch, name: "contains"}])
          ] do
        error = refuse(~s(use Cupel.Eval, dataset: "d", scorers: #{scorers}))
        assert Exception.message(error) =~ ":scorers"
        assert Exception.message(error) =~ "same name"
      end
    end

    test "accepts the same scorer twice under distinct names" do
      m =
        compile("""
        use Cupel.Eval,
          dataset: "d",
          scorers: [Cupel.Scorers.ExactMatch, {Cupel.Scorers.ExactMatch, name: "exact_again"}]
        def task(input), do: {:ok, input}
        """)

      assert length(m.scorers()) == 2
    end
  end
end
