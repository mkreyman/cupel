defmodule Cupel.EvalsCLITest do
  use Cupel.DataCase, async: true

  import ExUnit.CaptureIO

  alias Cupel.Datasets
  alias Cupel.Evals
  alias Cupel.Evals.CLI
  alias Cupel.Experiment
  alias Cupel.Test.SampleEval
  alias Cupel.Test.Shell
  alias Mix.Tasks.Cupel.Eval, as: EvalTask

  setup do
    cfg = config([])
    {:ok, ds} = Datasets.create_dataset(%{name: "sample-eval"}, config: cfg)

    for {q, expected} <- [{"a", "a"}, {"b", "b"}, {"c", "not c"}] do
      {:ok, _} =
        Datasets.add_example(ds, example(input: %{"q" => q}, expected: %{"value" => expected}),
          config: cfg
        )
    end

    {:ok, _} = Datasets.add_example(ds, example(input: %{"other" => 1}), config: cfg)
    %{cfg: cfg, ds: ds}
  end

  defp lines do
    receive do
      {:shell, kind, line} -> [{kind, line} | lines()]
    after
      0 -> []
    end
  end

  defp experiment_count, do: Repo.aggregate(Experiment, :count)

  # TC-1.14.8
  test "runs the declared dataset, prints the summary and exits 0", %{cfg: cfg, ds: ds} do
    assert CLI.run(["Cupel.Test.SampleEval", "--name", "t"], config: cfg, shell: Shell) == 0

    [{:info, header} | means] = lines()
    [x] = Repo.all(Experiment)

    assert header ==
             ~s(Experiment #{x.id} "t" on dataset "sample-eval": 4 examples run, 0 already done, 1 errors, 0 timed out.)

    assert x.dataset_id == ds.id

    assert means == [
             {:info, "  exact_match: mean 0.667 over 3 scored"},
             {:info, "  fun_scorer: mean 1.000 over 3 scored"}
           ]
  end

  # Hardening #11 item 32: the run above has an errored example and exits 0, so CI could
  # not fail on a broken eval.
  describe "--fail-on-error and --min-score" do
    test "--fail-on-error exits 2 when an example errored or timed out", %{cfg: cfg} do
      assert CLI.run(["Cupel.Test.SampleEval", "--name", "f", "--fail-on-error"],
               config: cfg,
               shell: Shell
             ) == 2

      assert {:error, "1 example errored or timed out (--fail-on-error)."} in lines()

      # A resumed run reports the experiment's errors, not only this run's.
      assert CLI.run(["Cupel.Test.SampleEval", "--name", "f", "--fail-on-error"],
               config: cfg,
               shell: Shell
             ) == 2

      assert {:error, "1 example errored or timed out (--fail-on-error)."} in lines()
    end

    test "--min-score NAME=X exits 2 when a mean is below X", %{cfg: cfg} do
      assert CLI.run(["Cupel.Test.SampleEval", "--name", "m1", "--min-score", "exact_match=0.9"],
               config: cfg,
               shell: Shell
             ) == 2

      assert {:error, "exact_match: mean 0.667 is below --min-score 0.9."} in lines()

      assert CLI.run(
               [
                 "Cupel.Test.SampleEval",
                 "--name",
                 "m2",
                 "--min-score",
                 "exact_match=0.6",
                 "--min-score",
                 "fun_scorer=1"
               ],
               config: cfg,
               shell: Shell
             ) == 0

      refute Enum.any?(lines(), &match?({:error, _}, &1))
    end

    # Lean review of #12: in the window where every example has a result but the other run
    # has not marked the experiment finished, the line must not claim "0 ... have no result".
    test "the unfinished line names a run still finishing when every example has a result" do
      assert CLI.unfinished(%{examples: 4, done: 4}) ==
               "The experiment is unfinished: every example has a result, but another run " <>
                 "of it is still finishing. Run the command again once it has."

      assert CLI.unfinished(%{examples: 4, done: 3}) =~ "1 of its 4 examples has no result yet"
    end

    # Hardening #12 review 11: an example another run of the same experiment holds is
    # skipped, so the experiment is unfinished and its counts cover only part of the
    # dataset; the flags cannot pass on that.
    test "an unfinished experiment fails --fail-on-error and --min-score, not a plain run",
         %{cfg: cfg, ds: ds} do
      test = self()

      holding = fn
        %{"other" => _} ->
          send(test, {:holding, self()})
          receive(do: (:go -> {:ok, "x"}))

        %{"q" => q} ->
          {:ok, q}
      end

      first =
        Task.async(fn ->
          Evals.run(ds.id, holding, SampleEval.scorers(),
            name: "u",
            concurrency: 1,
            config: cfg
          )
        end)

      assert_receive {:holding, held}, 5_000

      assert CLI.run(["Cupel.Test.SampleEval", "--name", "u", "--fail-on-error"],
               config: cfg,
               shell: Shell
             ) == 2

      unfinished =
        "The experiment is unfinished: 1 of its 4 examples has no result yet (another run " <>
          "of it holds them, or they were added during this run). Run the command again to " <>
          "finish it."

      assert {:error, unfinished} in lines()

      assert CLI.run(["Cupel.Test.SampleEval", "--name", "u", "--min-score", "exact_match=0.5"],
               config: cfg,
               shell: Shell
             ) == 2

      assert {:error, unfinished} in lines()

      assert CLI.run(["Cupel.Test.SampleEval", "--name", "u"], config: cfg, shell: Shell) == 0

      assert CLI.run(["Cupel.Test.SampleEval", "--name", "u", "--no-fail-on-error"],
               config: cfg,
               shell: Shell
             ) == 0

      refute Enum.any?(lines(), &match?({:error, _}, &1))

      send(held, :go)
      assert {:ok, %{finished_at: %DateTime{}}} = Task.await(first)

      # Finished now, with no errors and exact_match 0.667 (c scores 0, other is not scored).
      assert CLI.run(
               [
                 "Cupel.Test.SampleEval",
                 "--name",
                 "u",
                 "--fail-on-error",
                 "--min-score",
                 "exact_match=0.5"
               ],
               config: cfg,
               shell: Shell
             ) == 0

      refute Enum.any?(lines(), &match?({:error, _}, &1))
    end

    test "a --min-score that names no scorer, or is not NAME=X in 0..1, exits 1 first",
         %{cfg: cfg} do
      assert CLI.run(["Cupel.Test.SampleEval", "--min-score", "helpful=0.5"],
               config: cfg,
               shell: Shell
             ) == 1

      assert [{:error, message}] = lines()

      assert message ==
               "--min-score names helpful, which is not a scorer of Cupel.Test.SampleEval " <>
                 "(exact_match, fun_scorer)."

      for bad <- ["exact_match", "exact_match=x", "exact_match=1.5", "=0.5"] do
        assert CLI.run(["Cupel.Test.SampleEval", "--min-score", bad], config: cfg, shell: Shell) ==
                 1,
               bad

        assert [{:error, "Usage: mix cupel.eval" <> _}] = lines()
      end

      assert experiment_count() == 0
    end
  end

  test "--concurrency and --timeout reach the run", %{cfg: cfg} do
    assert CLI.run(
             ["Cupel.Test.SampleEval", "--name", "o", "--concurrency", "1", "--timeout", "5000"],
             config: cfg,
             shell: Shell
           ) == 0

    assert [{:info, "Experiment " <> _} | _] = lines()
  end

  test "a module that does not use Cupel.Eval exits 1 before any experiment", %{cfg: cfg} do
    assert CLI.run(["String"], config: cfg, shell: Shell) == 1

    assert lines() == [
             {:error,
              "String does not use Cupel.Eval (use Cupel.Eval, dataset: ..., scorers: ...; def task/1)."}
           ]

    assert CLI.run(["No.Such.Module.Anywhere"], config: cfg, shell: Shell) == 1

    assert lines() == [
             {:error,
              "No.Such.Module.Anywhere does not use Cupel.Eval (use Cupel.Eval, dataset: ..., scorers: ...; def task/1)."}
           ]

    assert experiment_count() == 0
  end

  test "a dataset that does not exist exits 1 before any experiment", %{cfg: cfg} do
    assert CLI.run(["Cupel.Test.MissingDatasetEval"], config: cfg, shell: Shell) == 1

    assert lines() == [
             {:error,
              ~s(No dataset "no-such-dataset" in scope t9. Create it on the Datasets screen, or with Cupel.Datasets.create_dataset/2.)}
           ]

    assert experiment_count() == 0
  end

  test "a missing module argument or a bad option exits 1", %{cfg: cfg} do
    assert CLI.run([], config: cfg, shell: Shell) == 1
    assert [{:error, "Usage: mix cupel.eval" <> _}] = lines()

    assert CLI.run(["Cupel.Test.SampleEval", "--concurrency", "zero"], config: cfg, shell: Shell) ==
             1

    assert [{:error, "Usage: mix cupel.eval" <> _}] = lines()

    assert CLI.run(["Cupel.Test.SampleEval", "--timeout", "0"], config: cfg, shell: Shell) == 1
    assert [{:error, "Usage: mix cupel.eval" <> _}] = lines()
    assert experiment_count() == 0
  end

  test "without task_version or --name, a rerun warns that it reused the results",
       %{cfg: cfg} do
    assert CLI.run(["Cupel.Test.SampleEval"], config: cfg, shell: Shell) == 0
    first = lines()
    refute Enum.any?(first, fn {_, line} -> line =~ "declares no task_version" end)
    [x] = Repo.all(Experiment)
    assert x.name == "Cupel.Test.SampleEval"

    assert CLI.run(["Cupel.Test.SampleEval"], config: cfg, shell: Shell) == 0

    assert [{:info, warning}, {:info, header} | _] = lines()

    assert warning ==
             "Cupel.Test.SampleEval declares no task_version, so this run reused the results of experiment #{x.id}. If the task changed, set task_version: in use Cupel.Eval or pass --name."

    assert header =~ "0 examples run, 4 already done"
  end

  test "a lost or slow database prints the error and exits 1" do
    down = config(repo: Cupel.Test.FailingRepo)
    assert CLI.run(["Cupel.Test.SampleEval"], config: down, shell: Shell) == 1
    assert [{:error, "Cupel could not reach the database" <> _}] = lines()

    slow = config(repo: Cupel.Test.TimeoutRepo)
    assert CLI.run(["Cupel.Test.SampleEval"], config: slow, shell: Shell) == 1
    assert [{:error, "Cupel could not finish in time" <> _}] = lines()
  end

  test "a declared scorer that is not a Cupel.Scorer exits 1 without an experiment",
       %{cfg: cfg} do
    assert CLI.run(["Cupel.Test.BadScorerEval"], config: cfg, shell: Shell) == 1
    assert lines() == [{:error, "The eval declares an invalid :scorers."}]
    assert experiment_count() == 0
  end

  # G20: a scorer entry whose constructor raises (a bad Judge option) when scorers/0 runs
  # is a refusal with exit 1, not a crash, and no experiment is created.
  test "scorers/0 raising exits 1 with the message and no experiment", %{cfg: cfg} do
    assert CLI.run(["Cupel.Test.RaisingScorersEval"], config: cfg, shell: Shell) == 1

    assert lines() == [
             {:error,
              "Cupel.Test.RaisingScorersEval.scorers/0 raised: Cupel.Scorers.Judge needs " <>
                ":rubric, a string"}
           ]

    assert experiment_count() == 0
  end

  describe "--instance" do
    # G22: --instance names the Cupel instance whose repo and prefix the run uses.
    test "runs against the named instance" do
      name = unique_name()
      # A redactor keeps the instance from logging its no-redactor warning.
      start_supervised!({Cupel, name: name, repo: Repo, redactors: [Cupel.Redactor.DropKeys]})

      assert CLI.run(["Cupel.Test.SampleEval", "--instance", Atom.to_string(name), "--name", "i"],
               shell: Shell
             ) == 0

      assert [{:info, "Experiment " <> header} | _] = lines()
      assert header =~ ~s("i" on dataset "sample-eval": 4 examples run)

      # An alias-shaped name, given without its Elixir. prefix.
      aliased = Module.concat(Cupel.Test.G22, "I#{System.unique_integer([:positive])}")

      start_supervised!(
        {Cupel, name: aliased, repo: Repo, redactors: [Cupel.Redactor.DropKeys]},
        id: aliased
      )

      assert CLI.run(["Cupel.Test.SampleEval", "--instance", inspect(aliased), "--name", "j"],
               shell: Shell
             ) == 0

      assert [{:info, "Experiment " <> header} | _] = lines()
      assert header =~ ~s("j" on dataset "sample-eval": 4 examples run)
    end

    test "an instance that is not started exits 1 naming it" do
      assert CLI.run(["Cupel.Test.SampleEval", "--instance", "Nobody.Started.This"],
               shell: Shell
             ) == 1

      assert lines() == [
               {:error,
                "Cupel is not started under the name Nobody.Started.This. Add {Cupel, name: " <>
                  "Nobody.Started.This, repo: MyApp.Repo} to your application's supervision tree."}
             ]

      assert CLI.run(["Cupel.Test.SampleEval", "--instance", "no_such_atom_for_g22_xyz"],
               shell: Shell
             ) == 1

      assert [{:error, "Cupel is not started under the name no_such_atom_for_g22_xyz." <> _}] =
               lines()

      # An alias whose atom exists but names no instance.
      assert CLI.run(["Cupel.Test.SampleEval", "--instance", "String"], shell: Shell) == 1
      assert [{:error, "Cupel is not started under the name String." <> _}] = lines()

      assert CLI.run(["Cupel.Test.SampleEval", "--instance", ""], shell: Shell) == 1
      assert [{:error, "Usage: mix cupel.eval" <> _}] = lines()
      assert experiment_count() == 0
    end
  end

  describe "mix cupel.eval" do
    test "exits 1 with a message when no Cupel instance is started" do
      output =
        capture_io(:stderr, fn ->
          assert catch_exit(EvalTask.run(["Cupel.Test.SampleEval"])) == {:shutdown, 1}
        end)

      assert output =~ "Cupel is not started"
    end

    test "exits 2 when --fail-on-error finds an errored example" do
      name = unique_name()
      start_supervised!({Cupel, name: name, repo: Repo, redactors: [Cupel.Redactor.DropKeys]})

      capture_io(fn ->
        output =
          capture_io(:stderr, fn ->
            assert catch_exit(
                     EvalTask.run([
                       "Cupel.Test.SampleEval",
                       "--instance",
                       Atom.to_string(name),
                       "--fail-on-error"
                     ])
                   ) == {:shutdown, 2}
          end)

        assert output =~ "errored or timed out (--fail-on-error)"
      end)
    end

    # G22
    test "--instance reaches the task" do
      output =
        capture_io(:stderr, fn ->
          assert catch_exit(
                   EvalTask.run(["Cupel.Test.SampleEval", "--instance", "Nobody.Started.This"])
                 ) == {:shutdown, 1}
        end)

      assert output =~ "Cupel is not started under the name Nobody.Started.This."
    end
  end
end
