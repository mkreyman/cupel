defmodule Cupel.Test.WriteFailingRepo do
  @moduledoc false
  # Reads go to Cupel.Test.Repo; every write raises the unavailable shape of
  # Cupel.Test.FailingRepo, so a LiveView test loads its page and then fails the write it
  # makes (US-1.16: the add form, an example delete). Selected through config.repo.

  alias Cupel.Test.{Repo, RepoErrors}

  # The writes only raise, by design.
  @dialyzer {:no_return,
             insert: 1,
             insert: 2,
             insert_all: 2,
             insert_all: 3,
             update: 1,
             update: 2,
             update_all: 2,
             update_all: 3,
             delete: 1,
             delete: 2,
             delete_all: 1,
             delete_all: 2}

  @spec all(term(), keyword()) :: term()
  def all(query, opts \\ []), do: Repo.all(query, opts)
  @spec one(term(), keyword()) :: term()
  def one(query, opts \\ []), do: Repo.one(query, opts)
  @spec get(term(), term(), keyword()) :: term()
  def get(queryable, id, opts \\ []), do: Repo.get(queryable, id, opts)
  @spec get_by(term(), term(), keyword()) :: term()
  def get_by(queryable, clauses, opts \\ []), do: Repo.get_by(queryable, clauses, opts)

  @spec aggregate(term(), atom(), keyword()) :: term()
  def aggregate(queryable, aggregate, opts \\ []) when is_list(opts),
    do: Repo.aggregate(queryable, aggregate, opts)

  @spec aggregate(term(), atom(), atom(), keyword()) :: term()
  def aggregate(queryable, aggregate, field, opts),
    do: Repo.aggregate(queryable, aggregate, field, opts)

  # A transaction runs (Cupel.Datasets creates a dataset and copies a span in one); the
  # write inside it raises.
  @spec transaction(term(), keyword()) :: term()
  def transaction(fun, opts \\ []), do: Repo.transaction(fun, opts)
  @spec rollback(term()) :: no_return()
  def rollback(value), do: Repo.rollback(value)

  @spec insert(term(), keyword()) :: no_return()
  def insert(_struct, _opts \\ []), do: raise(RepoErrors.unavailable())
  @spec insert_all(term(), list(), keyword()) :: no_return()
  def insert_all(_schema, _entries, _opts \\ []), do: raise(RepoErrors.unavailable())
  @spec update(term(), keyword()) :: no_return()
  def update(_changeset, _opts \\ []), do: raise(RepoErrors.unavailable())
  @spec update_all(term(), keyword(), keyword()) :: no_return()
  def update_all(_query, _updates, _opts \\ []), do: raise(RepoErrors.unavailable())
  @spec delete(term(), keyword()) :: no_return()
  def delete(_struct, _opts \\ []), do: raise(RepoErrors.unavailable())
  @spec delete_all(term(), keyword()) :: no_return()
  def delete_all(_queryable, _opts \\ []), do: raise(RepoErrors.unavailable())
end

defmodule Cupel.Test.DatasetTimeoutRepo do
  @moduledoc false
  # Delegates to Cupel.Test.Repo, except that a read from cupel_datasets raises the timeout
  # shape, so a trace loads and the add form's dataset list then times out (US-1.16).

  alias Cupel.Test.{Repo, RepoErrors}

  defp run(query, fun) do
    case query do
      %Ecto.Query{from: %{source: {_, Cupel.Dataset}}} -> raise RepoErrors.timeout()
      _ -> fun.()
    end
  end

  @spec all(term(), keyword()) :: term()
  def all(query, opts \\ []), do: run(query, fn -> Repo.all(query, opts) end)
  @spec one(term(), keyword()) :: term()
  def one(query, opts \\ []), do: run(query, fn -> Repo.one(query, opts) end)

  @spec insert_all(term(), list(), keyword()) :: term()
  def insert_all(schema, entries, opts \\ []), do: Repo.insert_all(schema, entries, opts)

  @spec insert(term(), keyword()) :: term()
  def insert(struct, opts \\ []), do: Repo.insert(struct, opts)

  @spec transaction(term(), keyword()) :: term()
  def transaction(fun, opts \\ []), do: Repo.transaction(fun, opts)
  @spec rollback(term()) :: no_return()
  def rollback(value), do: Repo.rollback(value)
end
