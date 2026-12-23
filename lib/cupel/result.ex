defmodule Cupel.Result do
  @moduledoc """
  One example's outcome in one experiment (table `cupel_results`). `status` is `:ok`,
  `:error` or `:timeout`; `output` is the task's output wrapped as `%{"value" => output}`
  (read it with `Cupel.Example.unwrap/1`), nil for an error or a timeout; `scores` maps
  each scorer's name to `%{"score" => float, "details" => map}` or `%{"error" => reason}`.

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # One row of cupel_results: one example's outcome in one experiment. `output` is the
  # task's output wrapped as %{"value" => output} (Cupel.Example.unwrap/1 reads it), nil
  # for an error or a timeout; `scores` maps each scorer's name to
  # %{"score" => float, "details" => map} or %{"error" => reason}.

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          experiment_id: pos_integer() | nil,
          example_id: pos_integer() | nil,
          output: map() | nil,
          scores: map(),
          status: :ok | :error | :timeout | nil,
          error: String.t() | nil,
          duration_us: non_neg_integer() | nil,
          example: Cupel.Example.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "cupel_results" do
    field :experiment_id, :id
    field :example_id, :id
    field :output, :map
    field :scores, :map, default: %{}
    field :status, Ecto.Enum, values: [:ok, :error, :timeout]
    field :error, :string
    field :duration_us, :integer
    # Virtual: the result's example, filled by Cupel.Evals.list_results/2.
    field :example, :any, virtual: true
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
