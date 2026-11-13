defmodule Cupel.Test.Clock do
  @moduledoc false
  # The test router's dashboard `:now` clock. The Plug session key "cupel_test_clock" names
  # an Agent the test started (under Cupel.DataCase.unique_name/0) that holds the current
  # DateTime, so a test moves time by updating its own Agent; nothing global is written.
  # Without the key the clock is the real one.

  @spec now(map()) :: DateTime.t()
  def now(session) do
    case Map.get(session, "cupel_test_clock") do
      nil -> DateTime.utc_now()
      agent -> Agent.get(agent, & &1)
    end
  end
end
