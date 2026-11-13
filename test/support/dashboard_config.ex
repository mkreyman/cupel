defmodule Cupel.Test.DashboardConfig do
  @moduledoc false
  # The test router's :config builder: a %Cupel.Config{} for Cupel.Test.Repo with the
  # overrides (a map or keyword list) in the session key "cupel_test_config". Keyword.merge
  # keeps one :repo, so an override such as `repo: Cupel.Test.FailingRepo` replaces the
  # default. Nothing global is written.

  alias Cupel.Config

  @spec build(map()) :: Config.t()
  def build(session) do
    overrides = Map.get(session, "cupel_test_config") || %{}
    Config.validate!(Keyword.merge([repo: Cupel.Test.Repo], Enum.to_list(overrides)))
  end
end
