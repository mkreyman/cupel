defmodule Cupel.Dataset do
  @moduledoc """
  A named set of examples in one scope (table `cupel_datasets`), as the `Cupel.Datasets`
  functions return it. `example_count` is filled by `Cupel.Datasets.list_datasets/1` and
  `Cupel.Datasets.get_dataset/2`.

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  # One row of cupel_datasets: a named set of examples in one scope (nil is one scope).
  # example_count is virtual, filled by Cupel.Datasets.list_datasets/1 and get_dataset/2.

  use Ecto.Schema

  import Ecto.Changeset

  alias Cupel.Span

  @max_name 200
  @max_name_bytes 800
  @max_description 2_000
  @max_scope_bytes 1_024

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          scope: String.t() | nil,
          name: String.t() | nil,
          description: String.t() | nil,
          example_count: non_neg_integer() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "cupel_datasets" do
    field :scope, :string
    field :name, :string
    field :description, :string
    field :example_count, :integer, virtual: true
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  # The changeset Cupel.Datasets.create_dataset/2 inserts: :name is required, every text
  # field must be text Postgres accepts (Cupel.Span.text?/1), and :scope is nil or a
  # non-empty string, because the unique index coalesces a nil scope to "".
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(dataset, attrs) do
    dataset
    |> cast(attrs, [:name, :description])
    # "" stays "" so it is refused below rather than silently becoming the nil scope.
    |> cast(attrs, [:scope], empty_values: [])
    |> validate_required([:name])
    |> validate_text([:scope, :name, :description])
    # Bounded so a name and scope always fit the unique index (a row of at most about
    # 2.7 KB) and a caller cannot store unbounded text per dataset (hardening #11 item 23).
    # The name in bytes too: 200 graphemes can hold kilobytes of combining marks, and
    # 800 + 1,024 bytes fits the index uncompressed (hardening #12 review 6).
    |> validate_length(:name, max: @max_name)
    |> validate_length(:name, max: @max_name_bytes, count: :bytes)
    |> validate_length(:description, max: @max_description)
    |> validate_length(:scope, max: @max_scope_bytes, count: :bytes)
    |> validate_change(:scope, fn :scope, scope ->
      if scope == "", do: [scope: "can't be blank"], else: []
    end)
    |> unique_constraint(:name, name: :cupel_datasets_scope_name_index)
  end

  defp validate_text(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, acc -> validate_change(acc, field, &text/2) end)
  end

  defp text(field, value), do: if(Span.text?(value), do: [], else: [{field, "is invalid"}])
end
