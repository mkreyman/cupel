defmodule Cupel.WorkTree do
  @moduledoc false

  # The processes that do Cupel's work for one instance: the task supervisor the writer
  # inserts through, the writer and the pruner. Cupel.Guardian starts it as a :temporary
  # child of the instance's work supervisor, so when it passes its restart intensity
  # (config :max_restarts in :max_seconds) it stops for good and the Guardian, not OTP,
  # decides when it comes back (US-1.18).

  use Supervisor

  alias Cupel.Config

  @doc "A :temporary supervisor spec for the work tree of `opts[:config]`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %Config{name: name} = Keyword.fetch!(opts, :config)

    %{
      id: Module.concat(name, WorkTree),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :temporary
    }
  end

  @doc "Starts the work tree of `opts[:config]`, registered as `Module.concat(name, WorkTree)`."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    %Config{name: name} = config = Keyword.fetch!(opts, :config)
    Supervisor.start_link(__MODULE__, config, name: Module.concat(name, WorkTree))
  end

  @impl Supervisor
  def init(%Config{} = config) do
    children = [
      {Task.Supervisor, name: Module.concat(config.name, TaskSupervisor)},
      {Cupel.Writer, config: config, name: Module.concat(config.name, Writer)},
      {Cupel.Pruner, config: config}
    ]

    Supervisor.init(children,
      strategy: :one_for_one,
      max_restarts: config.max_restarts,
      max_seconds: config.max_seconds
    )
  end
end
