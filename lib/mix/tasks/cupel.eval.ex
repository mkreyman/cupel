defmodule Mix.Tasks.Cupel.Eval do
  @shortdoc "Runs an eval module (use Cupel.Eval) over its dataset and prints the scores"

  @moduledoc """
  Runs an eval declared with `use Cupel.Eval` over its dataset in the host's database and
  prints one line for the experiment and one mean per scorer.

      mix cupel.eval MyApp.TicketEval
      mix cupel.eval MyApp.TicketEval --name try-3 --concurrency 2 --timeout 30000
      mix cupel.eval MyApp.TicketEval --instance MyApp.Cupel
      mix cupel.eval MyApp.TicketEval --fail-on-error --min-score helpful=0.8

  The experiment is named `--name`, else `"<Module>@<task_version>"` (or `"<Module>"`), so
  running the same command again resumes it and runs only the examples without a result.
  The task exits 1 when the module does not use `Cupel.Eval`, its scorers cannot be
  built, its dataset does not exist, a `--min-score` names no scorer of the eval, the
  instance is not started, or the database fails. After a run it exits 2 when
  `--fail-on-error` is given and an example of the experiment errored or timed out, or
  when a scorer's mean is below its `--min-score SCORER=X` (X from 0 to 1, repeatable; a
  scorer with no scored example fails it). With either flag it also exits 2 when the
  experiment is still unfinished after the run (another run of it holds some examples, or
  examples were added during the run), naming how many have no result, because its counts
  and means then cover only part of the dataset. Otherwise it exits 0, even when examples
  failed, so a CI step needs one of the two flags to fail on a broken eval.

  It starts the host application, so the Cupel instance in its supervision tree provides
  the repo and prefix: the one started with
  `name: <NAME>` when `--instance <NAME>` is given (an alias such as `MyApp.Cupel` or a
  plain atom such as `my_cupel`), else the one named `Cupel` (the default name).

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  use Mix.Task

  alias Cupel.Evals.CLI

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(argv) do
    Mix.Task.run("app.start")

    code = CLI.run(argv, shell: Mix.shell())

    if code != 0, do: exit({:shutdown, code})
    :ok
  end
end
