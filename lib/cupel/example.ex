defmodule Cupel.Example do
  @moduledoc """
  One example of a dataset (table `cupel_examples`): the `input` a task gets, the
  `expected` value a scorer compares with, and `metadata`. Each is stored as a JSON object;
  a value that is not one is stored wrapped as `%{"value" => v}`, and `unwrap/1` gives it
  back. A `Cupel.Scorer` receives the example as the first argument of `score/3`.
  `source_trace_id` and `source_span_id` name the span it was copied from, if any.

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # One row of cupel_examples: an input, the expected output and metadata, each a JSON
  # object. A value that is not an object is stored wrapped as %{"value" => v}; unwrap/1
  # reverses that for scorers and screens. (source_trace_id, source_span_id) is the
  # example's provenance when it was copied from a span; there is no foreign key to
  # cupel_spans, because the pruner deletes spans and an example outlives its span.

  use Ecto.Schema

  import Ecto.Changeset

  alias Cupel.Span

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          dataset_id: pos_integer() | nil,
          input: map(),
          expected: map(),
          metadata: map(),
          source_trace_id: String.t() | nil,
          source_span_id: String.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "cupel_examples" do
    belongs_to :dataset, Cupel.Dataset
    field :input, :map, default: %{}
    field :expected, :map, default: %{}
    field :metadata, :map, default: %{}
    field :source_trace_id, :string
    field :source_span_id, :string
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  # The changeset Cupel.Datasets.add_example/3 inserts for dataset_id: :input, :expected
  # and :metadata are JSON objects (default %{}) that Postgres can store
  # (Cupel.Span.json?/1). nil and a struct (a Date or Decimal casts as a map but is stored
  # as a JSON scalar that no :map field loads) are invalid.
  @spec changeset(t(), pos_integer(), map()) :: Ecto.Changeset.t()
  def changeset(example, dataset_id, attrs) do
    example
    |> cast(attrs, [:input, :expected, :metadata])
    |> put_change(:dataset_id, dataset_id)
    |> validate_json([:input, :expected, :metadata])
    |> foreign_key_constraint(:dataset_id)
  end

  # fetch_change, not validate_change: validate_change skips a nil change, which the NOT
  # NULL column would then refuse as a database error.
  defp validate_json(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, acc ->
      case fetch_change(acc, field) do
        {:ok, value} -> validate_object(acc, field, value)
        :error -> acc
      end
    end)
  end

  defp validate_object(changeset, field, value) do
    if is_map(value) and not is_struct(value) and Span.json?(value),
      do: changeset,
      else: add_error(changeset, field, "is invalid")
  end

  @doc """
  The value an example field holds: `v` for `%{"value" => v}` (how a value that is not a
  JSON object is stored), the map itself otherwise.
  """
  @spec unwrap(map()) :: term()
  def unwrap(%{"value" => value} = map) when map_size(map) == 1, do: value
  def unwrap(map), do: map

  @doc "Wraps `value` as `%{\"value\" => value}` unless it is already a JSON object."
  @spec wrap(term()) :: map()
  def wrap(value) when is_map(value) and not is_struct(value), do: value
  def wrap(value), do: %{"value" => value}
end
