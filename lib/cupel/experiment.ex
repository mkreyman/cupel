defmodule Cupel.Experiment do
  @moduledoc false

  # One row of cupel_experiments: a named run of a task over a dataset. The scope is copied
  # from the dataset when the row is first written. `stats` is virtual: what the run that
  # returned this struct did (examples it ran, results it found already stored, and its
  # errors and timeouts).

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
    timestamps(type: :utc_datetime_usec)
  end
end
