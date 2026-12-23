defmodule Cupel.Scorer do
  @moduledoc """
  A scorer judges one output of an eval task against its example.

  `score/3` gets the `%Cupel.Example{}`, the task's output (the term inside `{:ok, output}`)
  and the scorer's options, and returns `{:ok, score, details}` or `{:error, reason}`. A
  score is a number, or a boolean stored as `1.0` or `0.0`; `details` is a JSON-encodable
  map stored beside it. A scorer that returns an error, raises or answers outside this
  contract is stored as `%{"error" => reason}` and never changes the result's status.

  A scorer is named in an eval's `scorers:` list as a module or `{module, opts}`. Its name,
  the key of its score in each result, is `opts[:name]`, else the module's `name/1` when
  it defines one, else the module's last segment underscored (`Cupel.Scorers.ExactMatch`
  is `"exact_match"`).

  Built-in scorers:

    * `Cupel.Scorers.ExactMatch` - the unwrapped output equals the unwrapped expected value
    * `Cupel.Scorers.Contains` - the output string contains the expected string
      (`case_sensitive: false` by default)
    * `Cupel.Scorers.JsonMatch` - the fraction of `keys:` (default every expected key) whose
      values match between a map or JSON-string output and the expected map
    * `Cupel.Scorers.Judge` - a model judges the output against a rubric, through a
      function the host supplies (Cupel ships no HTTP client and holds no API key):

          Cupel.Scorers.Judge.new(
            judge_fn: &MyApp.LLM.complete/1,
            rubric: "Does {{output}} answer {{input}} as {{expected}} does?",
            name: "helpful"
          )

      `judge_fn` gets the prompt (the rubric with `{{input}}`, `{{expected}}` and
      `{{output}}` replaced by their JSON, then a line asking the judge to end its answer
      with `{"score": 0..1, "reason": "..."}`) and returns `{:ok, answer_text}` or
      `{:error, reason}`. The verdict is the JSON object that ends the answer; an answer
      with other text after it is the scorer error `:unparseable_judgement`. It is killed after `:timeout` (default 30,000 ms). `new/1` raises
      `ArgumentError` naming a missing or invalid option. Two judges in one eval need
      distinct `:name`s (default `"judge"`).

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  @doc "Scores `output` for `example`."
  @callback score(example :: Cupel.Example.t(), output :: term(), opts :: keyword()) ::
              {:ok, number() | boolean(), map()} | {:error, term()}

  @doc "The scorer's name for these options, when the default is not wanted."
  @callback name(opts :: keyword()) :: String.t()

  @optional_callbacks name: 1

  @typedoc "A scorer entry: a module or `{module, opts}`."
  @type t :: module() | {module(), keyword()}

  @doc """
  The name a scorer's score is stored under: `opts[:name]`, else `module.name(opts)` when
  exported, else the module's last segment underscored.
  """
  @spec name(t()) :: String.t()
  def name({module, opts}) when is_atom(module) and is_list(opts) do
    case Keyword.get(opts, :name) do
      name when is_binary(name) -> name
      _ -> module_name(module, opts)
    end
  end

  def name(module) when is_atom(module), do: name({module, []})

  defp module_name(module, opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :name, 1),
      do: module.name(opts),
      else: last_segment(module)
  end

  # An Erlang module (an atom without the Elixir. prefix) is named by itself.
  defp last_segment(module) do
    case Atom.to_string(module) do
      "Elixir." <> _ -> module |> Module.split() |> List.last() |> Macro.underscore()
      name -> name
    end
  end

  @doc false
  # {module, opts} for a scorer entry, or :error when it is not one.
  @spec normalize(term()) :: {:ok, {module(), keyword()}} | :error
  def normalize({module, opts}) when is_atom(module) and is_list(opts) do
    if Keyword.keyword?(opts) and scorer?(module), do: {:ok, {module, opts}}, else: :error
  end

  def normalize(module) when is_atom(module), do: normalize({module, []})
  def normalize(_), do: :error

  defp scorer?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :score, 3)
end
