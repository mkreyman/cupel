defmodule Cupel.Types.JSON do
  @moduledoc false

  # A jsonb column that holds any JSON value, not only an object: a messages list, a raw
  # prompt string, a number. Postgrex encodes and decodes jsonb with Jason, so every
  # function passes the term through; Cupel.Span.to_row/1 checks that it is encodable.

  use Ecto.Type

  @impl Ecto.Type
  def type, do: :map

  @impl Ecto.Type
  def cast(value), do: {:ok, value}

  @impl Ecto.Type
  def dump(value), do: {:ok, value}

  @impl Ecto.Type
  def load(value), do: {:ok, value}
end
