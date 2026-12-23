defmodule Cupel.Test.RepoErrors do
  @moduledoc false
  # The exception shapes a real repo raises, pinned from db_connection 2.10.3 and
  # postgrex 0.23.1 (the versions mix.lock resolves):
  #
  # - a query past its :timeout: the pool disconnects the connection and Postgrex cancels
  #   the statement, so the caller sees %Postgrex.Error{postgres: %{code: :query_canceled}}
  #   (measured against Postgres with `SELECT pg_sleep(2)` and `timeout: 200`). A caller
  #   holding a sandbox or ownership connection instead sees a DBConnection.ConnectionError
  #   whose message says it "timed out because it ... checked out the connection for
  #   longer than <n>ms", and a caller whose :timeout passes before the pool hands it a
  #   connection one that says "deadline reached while in queue".
  # - an unreachable database: DBConnection.ConnectionError, e.g. "tcp connect
  #   (localhost:5432): connection refused - :econnrefused".

  @doc "The error a refused connection raises."
  @spec unavailable() :: Exception.t()
  def unavailable do
    DBConnection.ConnectionError.exception(
      "tcp connect (localhost:5432): connection refused - :econnrefused"
    )
  end

  @doc "The error a query past its timeout raises (the Postgrex shape)."
  @spec timeout() :: Exception.t()
  def timeout do
    %Postgrex.Error{
      postgres: %{
        code: :query_canceled,
        pg_code: "57014",
        severity: "ERROR",
        message: "canceling statement due to user request"
      }
    }
  end

  @doc "The error a query past its timeout raises on an owned (sandbox) connection."
  @spec checkout_timeout() :: Exception.t()
  def checkout_timeout do
    DBConnection.ConnectionError.exception(
      "client #PID<0.1.0> timed out because it queued and checked out the connection for longer than 5000ms"
    )
  end

  @doc "The error a query raises when its timeout passes while it waits for a connection."
  @spec queue_timeout() :: Exception.t()
  def queue_timeout do
    DBConnection.ConnectionError.exception(
      "connection not available because deadline reached while in queue"
    )
  end
end

defmodule Cupel.Test.FailingRepo do
  @moduledoc false
  # Raises opts[:raise] when the caller passes it (Cupel.Store passes its opts through),
  # otherwise the unavailable shape. Selected through config.repo, never swapped globally.

  # Every function only raises, by design.
  @dialyzer :no_return

  alias Cupel.Test.RepoErrors

  defp fail!(opts), do: raise(Keyword.get(opts, :raise) || RepoErrors.unavailable())

  @spec insert_all(term(), list(), keyword()) :: no_return()
  def insert_all(_schema, _entries, opts \\ []), do: fail!(opts)
  @spec insert(term(), keyword()) :: no_return()
  def insert(_struct, opts \\ []), do: fail!(opts)
  @spec update(term(), keyword()) :: no_return()
  def update(_changeset, opts \\ []), do: fail!(opts)
  @spec update_all(term(), keyword(), keyword()) :: no_return()
  def update_all(_query, _updates, opts \\ []), do: fail!(opts)
  @spec all(term(), keyword()) :: no_return()
  def all(_query, opts \\ []), do: fail!(opts)
  @spec one(term(), keyword()) :: no_return()
  def one(_query, opts \\ []), do: fail!(opts)
  @spec get(term(), term(), keyword()) :: no_return()
  def get(_queryable, _id, opts \\ []), do: fail!(opts)
  @spec get_by(term(), term(), keyword()) :: no_return()
  def get_by(_queryable, _clauses, opts \\ []), do: fail!(opts)
  @spec aggregate(term(), atom(), keyword()) :: no_return()
  def aggregate(_queryable, _aggregate, opts \\ []) when is_list(opts), do: fail!(opts)
  @spec aggregate(term(), atom(), atom(), keyword()) :: no_return()
  def aggregate(_queryable, _aggregate, _field, opts), do: fail!(opts)
  @spec query(String.t(), list(), keyword()) :: no_return()
  def query(_sql, _params \\ [], opts \\ []), do: fail!(opts)
  @spec query!(String.t(), list(), keyword()) :: no_return()
  def query!(_sql, _params \\ [], opts \\ []), do: fail!(opts)
  @spec transaction(term(), keyword()) :: no_return()
  def transaction(_fun_or_multi, opts \\ []), do: fail!(opts)
  @spec delete_all(term(), keyword()) :: no_return()
  def delete_all(_queryable, opts \\ []), do: fail!(opts)
  @spec delete(term(), keyword()) :: no_return()
  def delete(_struct, opts \\ []), do: fail!(opts)
end

defmodule Cupel.Test.UnstartedRepo do
  @moduledoc false
  # A real Ecto repo that no test starts: every call raises Ecto's "could not lookup Ecto
  # repo" RuntimeError, as a host's repo does while it is down or restarting.
  use Ecto.Repo, otp_app: :cupel, adapter: Ecto.Adapters.Postgres
end

defmodule Cupel.Test.TimeoutRepo do
  @moduledoc false
  # Every call raises the timeout shape, as a repo whose queries all exceed their timeout.

  @dialyzer :no_return

  alias Cupel.Test.RepoErrors

  defp fail!, do: raise(RepoErrors.timeout())

  @spec insert_all(term(), list(), keyword()) :: no_return()
  def insert_all(_schema, _entries, _opts \\ []), do: fail!()
  @spec insert(term(), keyword()) :: no_return()
  def insert(_struct, _opts \\ []), do: fail!()
  @spec update(term(), keyword()) :: no_return()
  def update(_changeset, _opts \\ []), do: fail!()
  @spec update_all(term(), keyword(), keyword()) :: no_return()
  def update_all(_query, _updates, _opts \\ []), do: fail!()
  @spec all(term(), keyword()) :: no_return()
  def all(_query, _opts \\ []), do: fail!()
  @spec one(term(), keyword()) :: no_return()
  def one(_query, _opts \\ []), do: fail!()
  @spec get(term(), term(), keyword()) :: no_return()
  def get(_queryable, _id, _opts \\ []), do: fail!()
  @spec get_by(term(), term(), keyword()) :: no_return()
  def get_by(_queryable, _clauses, _opts \\ []), do: fail!()
  @spec aggregate(term(), atom(), keyword()) :: no_return()
  def aggregate(_queryable, _aggregate, opts \\ []) when is_list(opts), do: fail!()
  @spec aggregate(term(), atom(), atom(), keyword()) :: no_return()
  def aggregate(_queryable, _aggregate, _field, _opts), do: fail!()
  @spec query(String.t(), list(), keyword()) :: no_return()
  def query(_sql, _params \\ [], _opts \\ []), do: fail!()
  @spec transaction(term(), keyword()) :: no_return()
  def transaction(_fun_or_multi, _opts \\ []), do: fail!()
  @spec delete_all(term(), keyword()) :: no_return()
  def delete_all(_queryable, _opts \\ []), do: fail!()
  @spec delete(term(), keyword()) :: no_return()
  def delete(_struct, _opts \\ []), do: fail!()
end

defmodule Cupel.Test.PagedFailingRepo do
  @moduledoc false
  # Delegates to Cupel.Test.Repo for a query whose offset is absent or 0, and raises the
  # unavailable shape for any later page, so a LiveView test loads page 1 and then fails on
  # page 2 without changing its config. The offset is read from the Ecto query (a real
  # repo refuses :offset as an option); a call without a query (insert, query/3) delegates.

  alias Cupel.Test.{Repo, RepoErrors}

  defp run(query, fun) do
    if first_page?(query), do: fun.(), else: raise(RepoErrors.unavailable())
  end

  @doc "The offset an Ecto query skips, 0 when it has none or is not a query."
  @spec query_offset(term()) :: non_neg_integer()
  def query_offset(%Ecto.Query{offset: %{expr: expr, params: params}}) do
    case expr do
      n when is_integer(n) -> n
      {:^, _, [ix]} -> params |> Enum.at(ix) |> elem(0)
    end
  end

  def query_offset(_), do: 0

  defp first_page?(query), do: query_offset(query) == 0

  @spec insert_all(term(), list(), keyword()) :: term()
  def insert_all(schema, entries, opts \\ []),
    do: run(nil, fn -> Repo.insert_all(schema, entries, opts) end)

  @spec insert(term(), keyword()) :: term()
  def insert(struct, opts \\ []), do: run(nil, fn -> Repo.insert(struct, opts) end)
  @spec update(term(), keyword()) :: term()
  def update(changeset, opts \\ []), do: run(nil, fn -> Repo.update(changeset, opts) end)

  @spec update_all(term(), keyword(), keyword()) :: term()
  def update_all(query, updates, opts \\ []),
    do: run(query, fn -> Repo.update_all(query, updates, opts) end)

  @spec all(term(), keyword()) :: term()
  def all(query, opts \\ []), do: run(query, fn -> Repo.all(query, opts) end)
  @spec one(term(), keyword()) :: term()
  def one(query, opts \\ []), do: run(query, fn -> Repo.one(query, opts) end)
  @spec get(term(), term(), keyword()) :: term()
  def get(queryable, id, opts \\ []), do: run(queryable, fn -> Repo.get(queryable, id, opts) end)

  @spec get_by(term(), term(), keyword()) :: term()
  def get_by(queryable, clauses, opts \\ []),
    do: run(queryable, fn -> Repo.get_by(queryable, clauses, opts) end)

  @spec aggregate(term(), atom(), keyword()) :: term()
  def aggregate(queryable, aggregate, opts \\ []) when is_list(opts),
    do: run(queryable, fn -> Repo.aggregate(queryable, aggregate, opts) end)

  @spec aggregate(term(), atom(), atom(), keyword()) :: term()
  def aggregate(queryable, aggregate, field, opts),
    do: run(queryable, fn -> Repo.aggregate(queryable, aggregate, field, opts) end)

  @spec query(String.t(), list(), keyword()) :: term()
  def query(sql, params \\ [], opts \\ []), do: run(nil, fn -> Repo.query(sql, params, opts) end)

  @spec transaction(term(), keyword()) :: term()
  def transaction(fun_or_multi, opts \\ []),
    do: run(nil, fn -> Repo.transaction(fun_or_multi, opts) end)

  @spec delete_all(term(), keyword()) :: term()
  def delete_all(queryable, opts \\ []),
    do: run(queryable, fn -> Repo.delete_all(queryable, opts) end)

  @spec delete(term(), keyword()) :: term()
  def delete(struct, opts \\ []), do: run(nil, fn -> Repo.delete(struct, opts) end)
end
