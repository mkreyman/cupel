defmodule Cupel.Test.Repo do
  @moduledoc false
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end

defmodule Cupel.Test.ReaderRepo do
  @moduledoc false
  # What a host passes as :query_sql_repo (#10): the same database, logged in as a role that
  # can read Cupel's tables only. test_helper.exs creates the role. It has its own pool, so
  # it does not see the rows a sandboxed test wrote.
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres, read_only: true

  @role "cupel_test_reader"
  @tables ~w(cupel_spans cupel_datasets cupel_examples cupel_experiments cupel_results)

  @spec role() :: String.t()
  def role, do: @role

  # Two suites may run this at once. On one server both can find the role missing: the second
  # CREATE is a no-op. In one database they take turns, since two GRANTs on a table collide.
  @spec setup!(module()) :: :ok
  def setup!(repo) do
    {:ok, :ok} = repo.transaction(fn -> create_and_grant!(repo) end)
    :ok
  end

  defp create_and_grant!(repo) do
    repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [@role])

    repo.query!("""
    DO $$ BEGIN
      CREATE ROLE #{@role} LOGIN PASSWORD '#{@role}';
    EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
    END $$
    """)

    for table <- @tables do
      %{rows: [[granted?]]} =
        repo.query!("SELECT has_table_privilege($1, $2, 'SELECT')", [@role, "public." <> table])

      unless granted?, do: repo.query!("GRANT SELECT ON public.#{table} TO #{@role}")
    end

    :ok
  end
end
