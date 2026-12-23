defmodule Cupel.Experiment do
  @moduledoc """
  One run of an eval's task over a dataset (table `cupel_experiments`), as `Cupel.Eval`
  runs and the `Cupel.Evals` functions return it. `stats` says what the run that returned
  the struct did (`run`, `skipped`, `errors`, `timeouts`); `dataset_name`, `result_count`
  and `stalled` are filled by `Cupel.Evals.list_experiments/1` and
  `Cupel.Evals.get_experiment/2`.

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # One row of cupel_experiments: a named run of a task over a dataset. The scope is copied
  # from the dataset when the row is first written. `stats` is virtual: what the run that
  # returned this struct did (examples it ran, results it found already stored, and its
  # errors and timeouts). `dataset_name`, `result_count` and `stalled` are virtual too,
  # filled by the read functions (Cupel.Evals.list_experiments/1, get_experiment/2):
  # `stalled` is true when no result was stored within the `:stopped_after` window (the
  # start counts as the first activity), measured with the database's clock.

  use Ecto.Schema

  @type stats :: %{
          run: non_neg_integer(),
          skipped: non_neg_integer(),
          errors: non_neg_integer(),
          timeouts: non_neg_integer()
        }

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          dataset_id: pos_integer() | nil,
          scope: String.t() | nil,
          name: String.t() | nil,
          task_version: String.t() | nil,
          metadata: map(),
          started_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil,
          stats: stats() | nil,
          dataset_name: String.t() | nil,
          result_count: non_neg_integer() | nil,
          stalled: boolean() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "cupel_experiments" do
    field :dataset_id, :id
    field :scope, :string
    field :name, :string
    field :task_version, :string
    field :metadata, :map, default: %{}
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :stats, :map, virtual: true
    field :dataset_name, :string, virtual: true
    field :result_count, :integer, virtual: true
    field :stalled, :boolean, virtual: true
    timestamps(type: :utc_datetime_usec)
  end
end
