defmodule Cupel.Test.LogCapture do
  @moduledoc false
  # :logger handlers of a test's own: forward/1 sends one instance's events to the test,
  # capture_log/2 returns every process's log text.
  #
  # Tests use these and never ExUnit.CaptureLog (or @tag :capture_log). It ends with
  # Logger.flush/0, which lists the logger's handlers and then reads each one; on OTP 26 it
  # raises a MatchError when another async test adds or removes a handler in between.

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

  @doc """
  Runs `fun` and returns what every process logged meanwhile, formatted with `opts` (as
  `Logger.default_formatter/1` takes them). Other async tests log too, so assert on lines
  that only this test can write.
  """
  @spec capture_log(keyword(), (-> term())) :: String.t()
  def capture_log(opts \\ [], fun) do
    id = :"cupel_log_#{System.unique_integer([:positive])}"
    {:ok, io} = StringIO.open("")
    formatter = Logger.default_formatter([colors: [enabled: false]] ++ opts)
    :ok = :logger.add_handler(id, __MODULE__, %{formatter: formatter, config: %{io: io}})

    try do
      fun.()
    after
      :logger.remove_handler(id)
    end

    {:ok, {_input, output}} = StringIO.close(io)
    output
  end

  @doc false
  @spec log(:logger.log_event(), :logger.handler_config()) :: :ok
  def log(%{meta: %{cupel: name}, level: level, msg: msg}, %{config: %{pid: pid, name: name}}) do
    send(pid, {:cupel_log, level, message(msg)})
    :ok
  end

  # A handler runs in the process that logs, so the text is written before its call returns.
  def log(event, %{config: %{io: io}, formatter: {module, config}}) do
    IO.write(io, module.format(event, config))
  catch
    # Another process was logging when the capture ended and closed its device.
    _kind, _reason -> :ok
  end

  def log(_event, _config), do: :ok

  defp message({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp message({:report, report}), do: inspect(report)
  defp message({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
