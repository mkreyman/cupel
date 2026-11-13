defmodule Cupel.Web.Experiments do
  @moduledoc false

  # What the three experiments screens share (US-1.17): their fixed strings, paths, paging,
  # the run status, and how scores, differences and long text are written. Pure functions.

  alias Cupel.Example
  alias Cupel.Experiment
  alias Cupel.Result

  @page_size 50
  @int8_max 9_223_372_036_854_775_807

  @not_found "This experiment does not exist, or it is outside the scopes you can see."
  @no_scopes "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope."

  @doc "Rows per page on every experiments screen."
  @spec page_size() :: pos_integer()
  def page_size, do: @page_size

  @doc "The #experiment-not-found text."
  @spec not_found() :: String.t()
  def not_found, do: @not_found

  @doc "The no-scopes text (README fixed strings)."
  @spec no_scopes() :: String.t()
  def no_scopes, do: @no_scopes

  ## Paths

  @doc "The experiments list under the mount `base`, with `query` params (nil values dropped)."
  @spec list_path(String.t(), keyword()) :: String.t()
  def list_path(base, query \\ []), do: with_query(root(base) <> "/experiments", query)

  @doc "One experiment's page."
  @spec experiment_path(String.t(), pos_integer(), keyword()) :: String.t()
  def experiment_path(base, id, query \\ []),
    do: with_query(root(base) <> "/experiments/#{id}", query)

  @doc "The compare page of experiments `a` and `b`."
  @spec compare_path(String.t(), pos_integer(), pos_integer(), keyword()) :: String.t()
  def compare_path(base, a, b, query \\ []),
    do: with_query(root(base) <> "/experiments/compare", [a: a, b: b] ++ query)

  defp root(base), do: String.trim_trailing(base, "/")

  defp with_query(path, query) do
    case for({k, v} <- query, not is_nil(v), do: {k, v}) do
      [] -> path
      query -> path <> "?" <> URI.encode_query(query)
    end
  end

  ## Params and paging

  @doc "A positive 64-bit id from a URL param, or nil."
  @spec parse_id(term()) :: pos_integer() | nil
  def parse_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 and n <= @int8_max -> n
      _ -> nil
    end
  end

  def parse_id(_), do: nil

  @doc "A page number from a URL param; anything malformed is page 1."
  @spec parse_page(term()) :: pos_integer()
  def parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  def parse_page(_), do: 1

  @doc "The page param written into a URL: nil for page 1."
  @spec page_param(pos_integer()) :: pos_integer() | nil
  def page_param(1), do: nil
  def page_param(page), do: page

  @doc "The last page of `count` rows (1 when there are none)."
  @spec last_page(non_neg_integer()) :: pos_integer()
  def last_page(count), do: max(div(count + @page_size - 1, @page_size), 1)

  @doc """
  `{:past_end, last}` when `page` lies past the last page while `count` is positive
  (README Shared screen rules: the screen moves to the last page), else `:ok`.
  """
  @spec within_last_page(non_neg_integer(), pos_integer()) :: :ok | {:past_end, pos_integer()}
  def within_last_page(count, page) do
    last = last_page(count)
    if count > 0 and page > last, do: {:past_end, last}, else: :ok
  end

  @doc "The `:limit` and `:offset` of `page`."
  @spec page_opts(pos_integer()) :: keyword()
  def page_opts(page), do: [limit: @page_size, offset: (page - 1) * @page_size]

  ## Status

  @doc """
  The run status of an experiment: `:finished` once `finished_at` is set, `:stopped` when
  no result was stored within the stopped window, `:running` otherwise.
  """
  @spec status(%{finished_at: DateTime.t() | nil, stalled: boolean() | nil}) ::
          :finished | :stopped | :running
  def status(%{finished_at: %DateTime{}}), do: :finished
  def status(%{stalled: true}), do: :stopped
  def status(_), do: :running

  @doc "The status as a list label."
  @spec status_label(:finished | :stopped | :running) :: String.t()
  def status_label(:finished), do: "Finished"
  def status_label(:stopped), do: "Stopped"
  def status_label(:running), do: "Running"

  @doc "The #experiment-status sentence for a status and a summary."
  @spec status_text(:finished | :stopped | :running, %{
          examples: non_neg_integer(),
          done: non_neg_integer()
        }) :: String.t()
  def status_text(:finished, %{examples: n}), do: "Finished: #{n} examples"

  def status_text(:stopped, %{examples: n, done: done}),
    do: "Stopped at #{done} of #{n} examples. Run the same command again to finish it."

  def status_text(:running, %{examples: n, done: done}),
    do: "Running: #{done} of #{n} examples"

  @doc ~s(A result status as its label: "OK", "Error" or "Timeout".)
  @spec result_label(Result.t() | atom()) :: String.t()
  def result_label(%Result{status: status}), do: result_label(status)
  def result_label(:ok), do: "OK"
  def result_label(:timeout), do: "Timeout"
  def result_label(_), do: "Error"

  ## Scores

  @doc "A score to 3 decimals; blank for nil."
  @spec score(number() | nil) :: String.t()
  def score(nil), do: ""
  def score(n) when is_number(n), do: :erlang.float_to_binary(n / 1, decimals: 3)

  @doc """
  `b - a` to 3 decimals, a positive difference prefixed "+", with its direction
  (`:up`, `:down` or `:same`), or `{"—", :none}` unless both are numbers.
  """
  @spec diff(number() | nil, number() | nil) :: {String.t(), :up | :down | :same | :none}
  def diff(a, b) when is_number(a) and is_number(b) do
    d = Float.round((b - a) / 1, 3)

    cond do
      d > 0 -> {"+" <> score(d), :up}
      d < 0 -> {score(d), :down}
      true -> {score(0.0), :same}
    end
  end

  def diff(_a, _b), do: {"—", :none}

  @doc """
  The scorer names present in `means` (a summary's) and in the score maps of `results`,
  sorted, so a scorer that only ever errored still gets a column.
  """
  @spec scorer_names([map()], [Result.t() | nil]) :: [String.t()]
  def scorer_names(means_list, results) do
    from_means = Enum.flat_map(means_list, &Map.keys/1)
    from_results = for %Result{scores: scores} <- results, name <- Map.keys(scores), do: name
    (from_means ++ from_results) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  One scorer's cell of a result: `{:score, value, reason}`, `{:error, text}` for a scorer
  that failed, or `:none` when the result holds no entry for it.
  """
  @spec score_cell(Result.t() | nil, String.t()) ::
          {:score, number(), String.t() | nil} | {:error, String.t()} | :none
  def score_cell(%Result{scores: scores}, name) do
    case Map.get(scores, name) do
      %{"score" => s} = entry when is_number(s) -> {:score, s, reason(entry)}
      %{"error" => e} -> {:error, cut(to_text(e), 120)}
      _ -> :none
    end
  end

  def score_cell(nil, _name), do: :none

  defp reason(%{"details" => %{"reason" => r}}) when not is_nil(r), do: cut(to_text(r), 120)
  defp reason(_), do: nil

  @doc "A result's number for `name`, or nil when it holds none (or is not OK)."
  @spec score_value(Result.t() | nil, String.t()) :: number() | nil
  def score_value(%Result{status: :ok} = result, name) do
    case score_cell(result, name) do
      {:score, s, _} -> s
      _ -> nil
    end
  end

  def score_value(_, _), do: nil

  ## Text

  @doc "An example's input as text, cut to `max` characters."
  @spec input_text(Example.t() | nil, pos_integer()) :: String.t()
  def input_text(%Example{input: input}, max),
    do: input |> Example.unwrap() |> to_text() |> cut(max)

  def input_text(_, _max), do: ""

  @doc "A result's output as text, cut to `max` characters; blank when it has none."
  @spec output_text(Result.t(), pos_integer()) :: String.t()
  def output_text(%Result{output: nil}, _max), do: ""

  def output_text(%Result{output: output}, max),
    do: output |> Example.unwrap() |> to_text() |> cut(max)

  @doc "A value as text: a string as is, anything else as JSON."
  @spec to_text(term()) :: String.t()
  def to_text(value) when is_binary(value), do: value

  def to_text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  @doc "`text` cut to `max` characters, with an ellipsis when it was longer."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end

  @doc "The experiment's label in a picker: its name and task version."
  @spec label(Experiment.t()) :: String.t()
  def label(%Experiment{name: name, task_version: nil}), do: name
  def label(%Experiment{name: name, task_version: v}), do: "#{name} (#{v})"
end
