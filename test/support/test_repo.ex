defmodule Cupel.Test.Repo do
  @moduledoc false
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end
