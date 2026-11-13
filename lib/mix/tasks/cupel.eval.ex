defmodule Mix.Tasks.Cupel.Eval do
  @shortdoc "Runs an eval module (use Cupel.Eval) over its dataset and prints the scores"

  @moduledoc """
  Runs an eval declared with `use Cupel.Eval` over its dataset in the host's database and
  prints one line for the experiment and one mean per scorer.

      mix cupel.eval MyApp.TicketEval
      mix cupel.eval MyApp.TicketEval --name try-3 --concurrency 2 --timeout 30000

  The experiment is named `--name`, else `"<Module>@<task_version>"` (or `"<Module>"`), so
  running the same command again resumes it and runs only the examples without a result.
  The task exits 0 even when examples failed, and 1 when the module does not use
  `Cupel.Eval`, its dataset does not exist, or the database fails. It starts the host
  application, so the `Cupel` instance in its supervision tree provides the repo.
  """

  use Mix.Task

  alias Cupel.Evals.CLI

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(argv) do
    Mix.Task.run("app.start")

    code =
      case Cupel.Config.fetch(Cupel) do
        {:ok, config} ->
          CLI.run(argv, config: config, shell: Mix.shell())

        :error ->
          Mix.shell().error(
            "Cupel is not started. Add {Cupel, repo: MyApp.Repo} to your application's supervision tree."
          )

          1
      end

    if code == 1, do: exit({:shutdown, 1})
    :ok
  end
end
