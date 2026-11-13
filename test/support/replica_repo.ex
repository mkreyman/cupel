defmodule Cupel.Test.ReplicaRepo do
  @moduledoc false
  # The test router's `dashboard_repo:` (hardening #11 item 21): a read replica stand-in.
  # Each read goes to Cupel.Test.Repo (so the sandbox sees the test's rows) and reports
  # {:replica_read, function} to the calling LiveView's $callers; every write raises, as a
  # hot standby refuses it, so a write sent here fails the test.

  alias Cupel.Test.Repo

  defp read(fun, run) do
    for pid <- Process.get(:"$callers", []), do: send(pid, {:replica_read, fun})
    run.()
  end

  @spec all(term(), keyword()) :: term()
  def all(query, opts \\ []), do: read(:all, fn -> Repo.all(query, opts) end)
  @spec one(term(), keyword()) :: term()
  def one(query, opts \\ []), do: read(:one, fn -> Repo.one(query, opts) end)
  @spec exists?(term(), keyword()) :: term()
  def exists?(query, opts \\ []), do: read(:exists?, fn -> Repo.exists?(query, opts) end)
  @spec query(term(), list(), keyword()) :: term()
  def query(sql, params \\ [], opts \\ []),
    do: read(:query, fn -> Repo.query(sql, params, opts) end)

  @spec transaction(term(), keyword()) :: term()
  def transaction(fun, opts \\ []), do: read(:transaction, fn -> Repo.transaction(fun, opts) end)
  @spec rollback(term()) :: no_return()
  def rollback(value), do: Repo.rollback(value)
  @spec in_transaction?() :: boolean()
  def in_transaction?, do: Repo.in_transaction?()

  @spec insert(term(), keyword()) :: no_return()
  def insert(_struct, _opts), do: raise("write sent to the read replica: insert")
  @spec insert_all(term(), list(), keyword()) :: no_return()
  def insert_all(_schema, _rows, _opts),
    do: raise("write sent to the read replica: insert_all")

  @spec update_all(term(), keyword(), keyword()) :: no_return()
  def update_all(_query, _updates, _opts),
    do: raise("write sent to the read replica: update_all")

  @spec delete_all(term(), keyword()) :: no_return()
  def delete_all(_query, _opts), do: raise("write sent to the read replica: delete_all")
end
