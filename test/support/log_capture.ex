defmodule Cupel.Test.LogCapture do
  @moduledoc false
  # A :logger handler that forwards to one test process the events whose `cupel:` metadata
  # names one instance. ExUnit.CaptureLog captures only the calling process, and a Cupel
  # instance logs from its supervisor's process; filtering on the instance name keeps an
  # async test from seeing another test's instance.

  @doc """
  Forwards to the calling process, as `{:cupel_log, level, message}`, every event logged
  with `cupel: name` until the test exits.
  """
  @spec forward(atom()) :: :ok
  def forward(name) do
    id = :"cupel_log_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{config: %{pid: self(), name: name}})
    ExUnit.Callbacks.on_exit(fn -> :logger.remove_handler(id) end)
  end

  @doc false
  @spec log(:logger.log_event(), :logger.handler_config()) :: :ok
  def log(%{meta: %{cupel: name}, level: level, msg: msg}, %{config: %{pid: pid, name: name}}) do
    send(pid, {:cupel_log, level, message(msg)})
    :ok
  end

  def log(_event, _config), do: :ok

  defp message({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp message({:report, report}), do: inspect(report)
  defp message({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
