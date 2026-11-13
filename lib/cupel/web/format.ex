defmodule Cupel.Web.Format do
  @moduledoc false

  # How the dashboard writes numbers and times (README "User journey" 4). Pure functions;
  # every one returns "" for nil, so a template never prints "nil".

  @doc """
  The dashboard path of one trace under the mount path `base`. The trace id is
  percent-encoded as a single path segment, so an id holding `/`, `?` or `#` still reaches
  its own detail page. Every link to a trace is built here.
  """
  @spec trace_path(String.t(), String.t()) :: String.t()
  def trace_path(base, trace_id),
    do:
      String.trim_trailing(base, "/") <>
        "/traces/" <> URI.encode(trace_id, &URI.char_unreserved?/1)

  @doc "The dashboard path of one dataset under the mount path `base`."
  @spec dataset_path(String.t(), pos_integer()) :: String.t()
  def dataset_path(base, id) when is_integer(id),
    do: String.trim_trailing(base, "/") <> "/datasets/" <> Integer.to_string(id)

  @doc "A duration in microseconds: ms with one decimal below 1 s, else s with two."
  @spec duration(non_neg_integer() | nil) :: String.t()
  def duration(nil), do: ""

  def duration(us) when is_integer(us) and us >= 0 do
    tenths_of_ms = div(us + 50, 100)

    if tenths_of_ms < 10_000 do
      "#{div(tenths_of_ms, 10)}.#{rem(tenths_of_ms, 10)} ms"
    else
      hundredths_of_s = div(us + 5_000, 10_000)
      "#{div(hundredths_of_s, 100)}.#{pad2(rem(hundredths_of_s, 100))} s"
    end
  end

  def duration(_), do: ""

  @doc """
  A cost in USD: 4 decimals below $1, else 2; blank when nil. The places are chosen by the
  value rounded to 4 decimals, so 0.99995 reads "$1.00", not "$1.0000".
  """
  @spec cost(Decimal.t() | nil) :: String.t()
  def cost(nil), do: ""

  def cost(%Decimal{} = cost) do
    fine = Decimal.round(cost, 4)
    rounded = if Decimal.lt?(Decimal.abs(fine), 1), do: fine, else: Decimal.round(cost, 2)
    "$" <> Decimal.to_string(rounded, :normal)
  end

  def cost(_), do: ""

  @doc "A token count with thousands separators."
  @spec tokens(integer() | nil) :: String.t()
  def tokens(nil), do: ""

  def tokens(n) when is_integer(n) and n < 0, do: "-" <> tokens(-n)

  def tokens(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def tokens(_), do: ""

  @doc "A timestamp in UTC to the second, as `2026-11-12 14:03:07 UTC`."
  @spec timestamp(DateTime.t() | nil) :: String.t()
  def timestamp(nil), do: ""

  def timestamp(%DateTime{} = at) do
    at |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")
  end

  def timestamp(_), do: ""

  @doc ~s(A span status as its label: "OK" or "Error".)
  @spec status(:ok | :error | boolean()) :: String.t()
  def status(:error), do: "Error"
  def status(true), do: "Error"
  def status(_), do: "OK"

  defp pad2(n) when n < 10, do: "0#{n}"
  defp pad2(n), do: Integer.to_string(n)
end
