defmodule Cupel do
  @moduledoc """
  LLM tracing and evaluation stored in the host application's own Postgres.

  Add Cupel to your supervision tree:

      children = [
        MyApp.Repo,
        {Cupel, repo: MyApp.Repo}
      ]

  Every option is validated at start; a bad option fails the boot with an error that
  names it. Cupel reads no application environment.
  """

  use Supervisor

  alias Cupel.Config

  require Logger

  @typedoc "One span, as every ingest path produces it and the store writes it."
  @type span_map :: %{
          trace_id: String.t(),
          span_id: String.t(),
          parent_span_id: String.t() | nil,
          scope: String.t() | nil,
          kind: atom(),
          name: String.t(),
          model: String.t() | nil,
          provider: String.t() | nil,
          input: term(),
          output: term(),
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          cost: Decimal.t() | nil,
          status: :ok | :error,
          error: String.t() | nil,
          started_at: DateTime.t(),
          duration_us: non_neg_integer() | nil,
          attributes: map()
        }

  @doc """
  Returns a child spec for a Cupel instance. `opts[:name]` (default `Cupel`) names the
  instance, so one node may run several.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  Starts a Cupel instance. Validates `opts` (raising `ArgumentError` on a bad option) and
  stores the configuration before any child starts.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    config = Config.validate!(opts)
    Supervisor.start_link(__MODULE__, config, name: config.name)
  end

  @impl Supervisor
  def init(%Config{} = config) do
    :ok = Config.put(config)

    if config.redactors == [] do
      Logger.warning(Cupel.Redactor.no_redactor_warning(), cupel: config.name)
    end

    children = [
      {Task.Supervisor, name: Module.concat(config.name, TaskSupervisor)},
      {Cupel.Writer, config: config, name: Module.concat(config.name, Writer)},
      {Cupel.Pruner, config: config}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
