defmodule Cupel.Datasets do
  @moduledoc """
  Named datasets of examples, kept in the host's own Postgres, many of them copied from
  real spans, so a request that misbehaved in production becomes a test case.

  A dataset (`Cupel.Dataset`) has a name, unique within its scope (a `nil` scope is one
  scope), and examples (`Cupel.Example`), each an `input`, an `expected` output and
  `metadata`, all JSON objects. `copy_span_to_dataset/4` turns a stored span into an
  example; copying it again returns the example already there.

  ## Retention

  Datasets are deliberate, curated copies, so the pruner (`:retention`) never deletes
  them: a dataset, its examples, and the experiments and results run over it are kept
  until the host deletes them: `delete_example/2` removes one example with its results, and
  deleting a `cupel_datasets` row in the host's repo removes its examples, experiments and
  results with it (the foreign keys cascade). Their content is redacted like a span's: an
  example copied from
  a span holds the span's already redacted content, and `add_example/3` and every stored
  result run the instance's redactors first (see `Cupel.Redactor`).

  ## Options

  Every function takes:

    * `:config` - the `%Cupel.Config{}` whose repo and prefix to use (default: the
      instance started as `Cupel`; without one every call returns `{:error, :not_started}`)
    * `:scopes` - `:all` (default) or a list of scope strings the caller may see. With a
      list, a dataset whose scope is outside it is never returned, changed or written to,
      and a `nil` scope is never matched: nil-scope datasets are reached only under `:all`.
      Any other value sees nothing.
    * `:timeout` - per query, in ms (default 5,000)

  The list functions also take `:limit` (default 50, at most 200) and `:offset`.

  ## Errors

  A database that cannot be reached returns `{:error, :unavailable}`, a query past its
  timeout `{:error, :timeout}`; no function raises because of Cupel's own code. An id that
  is not a positive 64-bit integer, or text Postgres would refuse (invalid UTF-8, a NUL
  byte), names no row and is answered without a query.

  > #### Experimental {: .warning}
  >
  > Evals have not yet been used in a host application. This API may change in any 0.x
  > release.
  """

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Dataset
  alias Cupel.Example
  alias Cupel.Redactor.Pipeline
  alias Cupel.Span
  alias Cupel.Store

  @timeout 5_000
  @page_size 50
  @max_page_size 200
  @int8_max 9_223_372_036_854_775_807

  @typedoc """
  `:not_started` when no `:config` is given and no instance runs under `Cupel`;
  `:timeout` when a query ran past its timeout; `:unavailable` for any other database or
  connection failure.
  """
  @type error :: {:error, :not_started | :timeout | :unavailable}

  ## Datasets

  @doc """
  Creates a dataset from `attrs` (`:name` required; `:scope` and `:description` optional).

  Returns `{:error, changeset}` when the name is blank or already taken in that scope
  (`"has already been taken"` on `:name`), when a text field is text Postgres would refuse,
  when `:scope` is `""`, or when `opts[:scopes]` is a list the scope is not in (an error on
  `:scope`; nothing is written).
  """
  @spec create_dataset(map(), keyword()) ::
          {:ok, Dataset.t()} | {:error, Ecto.Changeset.t()} | error()
  def create_dataset(attrs, opts \\ []) when is_map(attrs) do
    changeset = %Dataset{} |> Dataset.changeset(attrs) |> allowed_scope(scopes(opts))

    with true <- changeset.valid?,
         {:ok, config} <- config(opts) do
      guard(fn -> insert_dataset(changeset, opts, config) end)
    else
      false -> {:error, %{changeset | action: :insert}}
      {:error, :not_started} = error -> error
    end
  end

  defp insert_dataset(changeset, opts, config) do
    case config.repo.insert(changeset, repo_opts(opts, config)) do
      {:ok, dataset} -> {:ok, %{dataset | example_count: 0}}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp allowed_scope(changeset, :all), do: changeset

  defp allowed_scope(changeset, scopes) do
    if Ecto.Changeset.get_field(changeset, :scope) in scopes,
      do: changeset,
      else: Ecto.Changeset.add_error(changeset, :scope, "is outside the allowed scopes")
  end

  @doc """
  Lists datasets newest first (`inserted_at` then `id`, descending), each with its
  `example_count`. Besides `:limit` and `:offset`, takes the filter `:scope`: a string
  matches that scope, and `scope: nil` matches the nil scope (`scope IS NULL`). The filter
  narrows what `:scopes` allows and never widens it.
  """
  @spec list_datasets(keyword()) :: {:ok, [Dataset.t()]} | error()
  def list_datasets(opts \\ []) do
    with {:ok, query} <- datasets_query(opts),
         {:ok, config} <- config(opts) do
      query =
        from(d in query,
          left_join: e in Example,
          on: e.dataset_id == d.id,
          group_by: d.id,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: ^limit(opts),
          offset: ^offset(opts),
          select: %{d | example_count: count(e.id)}
        )

      guard(fn -> {:ok, config.repo.all(query, repo_opts(opts, config))} end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  @doc "Counts the datasets `list_datasets/1` matches, ignoring `:limit` and `:offset`."
  @spec count_datasets(keyword()) :: {:ok, non_neg_integer()} | error()
  def count_datasets(opts \\ []) do
    with {:ok, query} <- datasets_query(opts),
         {:ok, config} <- config(opts) do
      query = select(query, [d], count(d.id))
      guard(fn -> {:ok, config.repo.one(query, repo_opts(opts, config))} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Returns the dataset with `id`, with its `example_count`, or `{:error, :not_found}` when
  there is none or its scope is outside `opts[:scopes]`.
  """
  @spec get_dataset(term(), keyword()) :: {:ok, Dataset.t()} | {:error, :not_found} | error()
  def get_dataset(id, opts \\ []) do
    with :ok <- valid_id(id),
         {:ok, query} <- visible_datasets(opts),
         {:ok, config} <- config(opts) do
      query
      |> where([d], d.id == ^id)
      |> one_with_count(opts, config)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Returns the dataset named `name` in `scope` (`nil` for the nil scope), with its
  `example_count`, or `{:error, :not_found}` when there is none or `scope` is outside
  `opts[:scopes]`.
  """
  @spec get_dataset_by_name(String.t() | nil, String.t(), keyword()) ::
          {:ok, Dataset.t()} | {:error, :not_found} | error()
  def get_dataset_by_name(scope, name, opts \\ []) do
    with :ok <- text(name),
         :ok <- if(is_nil(scope), do: :ok, else: text(scope)),
         {:ok, query} <- visible_datasets(opts),
         {:ok, config} <- config(opts) do
      query
      |> where([d], d.name == ^name)
      |> filter_scope(scope)
      |> one_with_count(opts, config)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  defp one_with_count(query, opts, config) do
    count = from(e in Example, where: e.dataset_id == parent_as(:dataset).id, select: count(e.id))
    query = select(query, [d], %{d | example_count: subquery(count)})

    guard(fn -> query |> config.repo.one(repo_opts(opts, config)) |> found() end)
  end

  defp found(nil), do: {:error, :not_found}
  defp found(row), do: {:ok, row}

  defp datasets_query(opts) do
    with {:ok, query} <- visible_datasets(opts) do
      scope_filter(query, Keyword.fetch(opts, :scope))
    end
  end

  defp scope_filter(query, :error), do: {:ok, query}
  defp scope_filter(query, {:ok, nil}), do: {:ok, filter_scope(query, nil)}

  defp scope_filter(query, {:ok, scope}),
    do: if(Span.text?(scope), do: {:ok, filter_scope(query, scope)}, else: :none)

  defp filter_scope(query, nil), do: where(query, [d], is_nil(d.scope))
  defp filter_scope(query, scope), do: where(query, [d], d.scope == ^scope)

  # The datasets the caller may see, or :none when that is no dataset at all.
  defp visible_datasets(opts) do
    query = from(d in Dataset, as: :dataset)

    case scopes(opts) do
      :all -> {:ok, query}
      [] -> :none
      scopes -> {:ok, where(query, [d], d.scope in ^scopes)}
    end
  end

  ## Examples

  @doc """
  Adds an example to `dataset` (a `%Cupel.Dataset{}`) from `attrs`: `:input`, `:expected`
  and `:metadata`, each a JSON object (default `%{}`). The example has no source span.

  Before the insert, the instance's `:redactors` run over the example (its `input` as a
  span's `:input`, `expected` as `:output`, `metadata` as `:attributes`; see
  `Cupel.Redactor`) and each field larger than `:max_field_bytes` is replaced with a
  truncation marker, as a span's would be. The example returned is the one stored.

  Returns `{:error, changeset}` for a value that is `nil`, a struct, not a map, or that
  Postgres cannot store (also after redaction), `{:error, :redactor_error}` when a
  redactor fails, and `{:error, :not_found}` when the dataset no longer exists or its scope
  is outside `opts[:scopes]` (checked against the stored dataset, not the struct). Nothing
  is written in any of these cases.
  """
  @spec add_example(Dataset.t(), map(), keyword()) ::
          {:ok, Example.t()}
          | {:error, Ecto.Changeset.t() | :not_found | :redactor_error}
          | error()
  def add_example(dataset, attrs, opts \\ [])

  def add_example(%Dataset{id: id}, attrs, opts) when is_map(attrs) do
    changeset = Example.changeset(%Example{}, id, attrs)

    with :ok <- valid_id(id),
         {:ok, config} <- config(opts),
         true <- changeset.valid? || {:error, %{changeset | action: :insert}},
         {:ok, changeset} <- redacted_example(changeset, id, config) do
      guard(fn -> visible_insert(id, changeset, opts, config) end)
    else
      :none -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def add_example(_dataset, _attrs, _opts), do: {:error, :not_found}

  # Redacts and bounds a valid example's fields (gap analysis G3), then validates the result
  # again: a custom redactor may return something Postgres cannot store.
  defp redacted_example(changeset, dataset_id, config) do
    example = Ecto.Changeset.apply_changes(changeset)

    span =
      Pipeline.content_span(%{
        name: "cupel.example",
        input: example.input,
        output: example.expected,
        attributes: example.metadata
      })

    case Pipeline.prepare(span, config) do
      {:ok, redacted} ->
        attrs = %{input: redacted.input, expected: redacted.output, metadata: redacted.attributes}
        changeset = Example.changeset(%Example{}, dataset_id, attrs)
        if changeset.valid?, do: {:ok, changeset}, else: {:error, %{changeset | action: :insert}}

      {:error, _} ->
        {:error, :redactor_error}
    end
  end

  defp visible_insert(id, changeset, opts, config) do
    with :ok <- dataset_visible(id, opts, config) do
      changeset |> config.repo.insert(repo_opts(opts, config)) |> inserted_example()
    end
  end

  defp inserted_example({:ok, example}), do: {:ok, example}

  defp inserted_example({:error, changeset}) do
    if Keyword.has_key?(changeset.errors, :dataset_id),
      do: {:error, :not_found},
      else: {:error, changeset}
  end

  # Under :all the foreign key answers for a missing dataset; under a list the stored
  # dataset's scope is checked, so a struct built or kept by the caller grants nothing.
  defp dataset_visible(id, opts, config) do
    case {scopes(opts), visible_datasets(opts)} do
      {:all, _} -> :ok
      {_, :none} -> {:error, :not_found}
      {_, {:ok, query}} -> query |> where([d], d.id == ^id) |> one_found(opts, config)
    end
  end

  defp one_found(query, opts, config) do
    query = select(query, [d], d.id)
    if config.repo.one(query, repo_opts(opts, config)), do: :ok, else: {:error, :not_found}
  end

  @doc """
  Lists the examples of dataset `dataset_id`, oldest first (by `id`), or `{:ok, []}` when
  the dataset does not exist or its scope is outside `opts[:scopes]`.
  """
  @spec list_examples(term(), keyword()) :: {:ok, [Example.t()]} | error()
  def list_examples(dataset_id, opts \\ []) do
    with :ok <- valid_id(dataset_id),
         {:ok, query} <- examples_query(dataset_id, opts),
         {:ok, config} <- config(opts) do
      query =
        from(e in query, order_by: [asc: e.id], limit: ^limit(opts), offset: ^offset(opts))

      guard(fn -> {:ok, config.repo.all(query, repo_opts(opts, config))} end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  @doc "Counts the examples `list_examples/2` returns, ignoring `:limit` and `:offset`."
  @spec count_examples(term(), keyword()) :: {:ok, non_neg_integer()} | error()
  def count_examples(dataset_id, opts \\ []) do
    with :ok <- valid_id(dataset_id),
         {:ok, query} <- examples_query(dataset_id, opts),
         {:ok, config} <- config(opts) do
      query = select(query, [e], count(e.id))
      guard(fn -> {:ok, config.repo.one(query, repo_opts(opts, config))} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  defp examples_query(dataset_id, opts) do
    with {:ok, datasets} <- visible_datasets(opts) do
      ids = select(datasets, [d], d.id)

      {:ok,
       from(e in Example, where: e.dataset_id == ^dataset_id and e.dataset_id in subquery(ids))}
    end
  end

  @doc """
  Deletes the example with `example_id` and returns it, or `{:error, :not_found}` when
  there is none or its dataset's scope is outside `opts[:scopes]` (nothing is deleted).
  Its results in past experiments go with it.
  """
  @spec delete_example(term(), keyword()) ::
          {:ok, Example.t()} | {:error, :not_found} | error()
  def delete_example(example_id, opts \\ []) do
    with :ok <- valid_id(example_id),
         {:ok, datasets} <- visible_datasets(opts),
         {:ok, config} <- config(opts) do
      ids = select(datasets, [d], d.id)

      query =
        from(e in Example,
          where: e.id == ^example_id and e.dataset_id in subquery(ids),
          select: e
        )

      guard(fn -> query |> config.repo.delete_all(repo_opts(opts, config)) |> deleted() end)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  defp deleted({1, [example]}), do: {:ok, example}
  defp deleted({0, _}), do: {:error, :not_found}

  ## Copying a span

  @doc """
  Copies the stored span (`trace_id`, `span_id`) into dataset `dataset_id` as an example:
  its stored (already redacted) input becomes `input` and its stored output `expected`,
  each wrapped as `%{"value" => v}` when it is not a JSON object, with metadata
  `%{"model", "name", "kind"}` from the span and the span as the example's source.

  Returns `{:ok, example, :created}`, or `{:ok, existing, :existing}` when the span is
  already in the dataset (two racing copies leave one example). Errors, none of which
  writes a row:

    * `{:error, :span_not_found}` - the span does not exist, was pruned, or its effective
      scope (its own, or its trace root's when its own is nil) is outside `opts[:scopes]`.
      The span is read first, so this precedes `:existing`.
    * `{:error, :not_found}` - the dataset does not exist or is outside `opts[:scopes]`,
      or the existing example was deleted while this copy ran.
    * `{:error, :scope_mismatch}` - the span's effective scope differs from the dataset's
      (`nil` equals `nil`).
  """
  @spec copy_span_to_dataset(term(), term(), term(), keyword()) ::
          {:ok, Example.t(), :created | :existing}
          | {:error, :span_not_found | :not_found | :scope_mismatch}
          | error()
  def copy_span_to_dataset(dataset_id, trace_id, span_id, opts \\ []) do
    with :ok <- valid_id(dataset_id),
         :ok <- span_ids(trace_id, span_id),
         {:ok, config} <- config(opts) do
      guard(fn -> copy(dataset_id, trace_id, span_id, opts, config) end)
    else
      :none -> {:error, :not_found}
      :no_span -> {:error, :span_not_found}
      {:error, :not_started} = error -> error
    end
  end

  # The span is read before the dataset and before any insert, so a span that is gone or
  # hidden answers :span_not_found even when an example of it exists.
  defp copy(dataset_id, trace_id, span_id, opts, config) do
    with {:ok, span, span_scope} <- read_span(trace_id, span_id, opts, config),
         {:ok, dataset} <- read_dataset(dataset_id, opts, config),
         :ok <- same_scope(span_scope, dataset.scope) do
      insert_copy(dataset, span, opts, config)
    end
  end

  # The MCP tool add_span_to_dataset (US-1.20) creates a dataset by name in the span's
  # effective scope; this reads that scope with the same query and the same visibility
  # copy_span_to_dataset/4 uses, so the two cannot disagree.
  @doc false
  @spec span_scope(term(), term(), keyword()) ::
          {:ok, String.t() | nil} | {:error, :span_not_found} | error()
  def span_scope(trace_id, span_id, opts \\ []) do
    with :ok <- span_ids(trace_id, span_id),
         {:ok, config} <- config(opts) do
      guard(fn -> read_span_scope(trace_id, span_id, opts, config) end)
    else
      :no_span -> {:error, :span_not_found}
      {:error, :not_started} = error -> error
    end
  end

  defp read_span_scope(trace_id, span_id, opts, config) do
    with {:ok, _span, scope} <- read_span(trace_id, span_id, opts, config), do: {:ok, scope}
  end

  defp span_ids(trace_id, span_id) do
    if Span.text?(trace_id) and Span.text?(span_id), do: :ok, else: :no_span
  end

  # One query: the span and its effective scope, the root found as Cupel.Store finds it
  # (the earliest span of the trace with no parent).
  defp read_span(trace_id, span_id, opts, config) do
    root =
      from(r in Span,
        where: r.trace_id == parent_as(:span).trace_id and is_nil(r.parent_span_id),
        order_by: [asc: r.started_at, asc: r.id],
        limit: 1,
        select: %{scope: r.scope}
      )

    query =
      from(s in Span,
        as: :span,
        left_lateral_join: r in subquery(root),
        on: true,
        where: s.trace_id == ^trace_id and s.span_id == ^span_id,
        select: {s, coalesce(s.scope, r.scope)}
      )

    query =
      case scopes(opts) do
        :all -> query
        scopes -> where(query, [s, r], coalesce(s.scope, r.scope) in ^scopes)
      end

    case config.repo.one(query, repo_opts(opts, config)) do
      {span, scope} -> {:ok, span, scope}
      nil -> {:error, :span_not_found}
    end
  end

  defp read_dataset(dataset_id, opts, config) do
    case visible_datasets(opts) do
      :none ->
        {:error, :not_found}

      {:ok, query} ->
        query
        |> where([d], d.id == ^dataset_id)
        |> config.repo.one(repo_opts(opts, config))
        |> found()
    end
  end

  defp same_scope(scope, scope), do: :ok
  defp same_scope(_span_scope, _dataset_scope), do: {:error, :scope_mismatch}

  # The name Postgres gives cupel_examples.dataset_id's foreign key (Cupel.Migration.V2).
  @dataset_fkey "cupel_examples_dataset_id_fkey"

  # ON CONFLICT (dataset_id, source_trace_id, source_span_id) DO NOTHING, then a read of
  # the row that won, so a retry or a racing copy returns the one example.
  #
  # No redaction pass here (unlike add_example/3): the span's content was redacted and
  # bounded before the span was stored, and this copies the stored row.
  defp insert_copy(dataset, span, opts, config) do
    now = now(opts)

    row = %{
      dataset_id: dataset.id,
      input: Example.wrap(span.input),
      expected: Example.wrap(span.output),
      metadata: %{
        "model" => span.model,
        "name" => span.name,
        "kind" => Atom.to_string(span.kind)
      },
      source_trace_id: span.trace_id,
      source_span_id: span.span_id,
      inserted_at: now,
      updated_at: now
    }

    insert_opts =
      repo_opts(opts, config) ++
        [
          on_conflict: :nothing,
          conflict_target: [:dataset_id, :source_trace_id, :source_span_id],
          returning: true
        ]

    case config.repo.insert_all(Example, [row], insert_opts) do
      {1, [example]} -> {:ok, example, :created}
      {0, _} -> existing(row, opts, config)
    end
  rescue
    # The dataset was deleted after read_dataset/3 found it; add_example/3 answers the same
    # race through foreign_key_constraint.
    e in Postgrex.Error ->
      case e do
        %{postgres: %{code: :foreign_key_violation, constraint: @dataset_fkey}} ->
          {:error, :not_found}

        _ ->
          reraise e, __STACKTRACE__
      end
  end

  defp existing(row, opts, config) do
    query =
      from(e in Example,
        where:
          e.dataset_id == ^row.dataset_id and e.source_trace_id == ^row.source_trace_id and
            e.source_span_id == ^row.source_span_id
      )

    case config.repo.one(query, repo_opts(opts, config)) do
      nil -> {:error, :not_found}
      example -> {:ok, example, :existing}
    end
  end

  ## Options

  defp config(opts) do
    case Keyword.get(opts, :config) do
      %Config{} = config ->
        {:ok, config}

      _ ->
        case Config.fetch(Cupel) do
          {:ok, config} -> {:ok, config}
          :error -> {:error, :not_started}
        end
    end
  end

  # The scope rule of Cupel.Store: :all, or a list of scope strings with entries Postgres
  # would refuse dropped; any other value (a list holding nil included) is an empty list.
  defp scopes(opts) do
    case Keyword.get(opts, :scopes, :all) do
      :all ->
        :all

      scopes when is_list(scopes) ->
        if Enum.all?(scopes, &is_binary/1), do: Enum.filter(scopes, &Span.text?/1), else: []

      _ ->
        []
    end
  end

  defp valid_id(id) when is_integer(id) and id > 0 and id <= @int8_max, do: :ok
  defp valid_id(_id), do: :none

  defp text(value), do: if(Span.text?(value), do: :ok, else: :none)

  defp limit(opts) do
    case Keyword.get(opts, :limit) do
      n when is_integer(n) and n > 0 -> min(n, @max_page_size)
      _ -> @page_size
    end
  end

  defp offset(opts) do
    case Keyword.get(opts, :offset) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      fun when is_function(fun, 0) -> fun.()
      _ -> DateTime.utc_now()
    end
  end

  # The caller's options other than this module's own go through to the repo (a real Ecto
  # repo refuses query keys such as :limit; the test repos read :raise), with the
  # instance's prefix and the default timeout.
  @own_opts [:config, :scopes, :scope, :limit, :offset, :now]

  defp repo_opts(opts, config) do
    opts
    |> Keyword.drop(@own_opts)
    |> Keyword.put(:prefix, config.prefix)
    |> Keyword.put_new(:timeout, @timeout)
  end

  defp guard(fun), do: Store.guard(fun)

  ## Copying a span into a dataset named by the caller

  # G16: the dashboard's "New dataset" and the MCP tool add_span_to_dataset with
  # dataset_name. The dataset named `name` in `scope` (created, or the one already there)
  # and the copy happen in one transaction: a copy that fails (the span or its root pruned
  # since the caller read the scope, so :span_not_found or :scope_mismatch) rolls back a
  # dataset it created, so no empty dataset is left behind. The span's content was redacted
  # when it was stored, so the copy needs no second redaction pass.
  @doc false
  @spec copy_span_to_named_dataset(String.t() | nil, String.t(), term(), term(), keyword()) ::
          {:ok, Dataset.t(), Example.t(), :created | :existing}
          | {:error, Ecto.Changeset.t()}
          | {:error, :span_not_found | :not_found | :scope_mismatch}
          | error()
  def copy_span_to_named_dataset(scope, name, trace_id, span_id, opts \\ []) do
    changeset =
      %Dataset{}
      |> Dataset.changeset(%{scope: scope, name: name})
      |> allowed_scope(scopes(opts))

    with :ok <- span_ids(trace_id, span_id),
         true <- changeset.valid? || {:error, %{changeset | action: :insert}},
         {:ok, config} <- config(opts) do
      guard(fn -> named_copy(changeset, trace_id, span_id, opts, config) end)
    else
      :no_span -> {:error, :span_not_found}
      {:error, _} = error -> error
    end
  end

  defp named_copy(changeset, trace_id, span_id, opts, config) do
    result =
      config.repo.transaction(
        fn ->
          with {:ok, dataset} <- named_dataset(changeset, opts, config),
               {:ok, example, outcome} <- copy(dataset.id, trace_id, span_id, opts, config) do
            {dataset, example, outcome}
          else
            {:error, reason} -> config.repo.rollback(reason)
          end
        end,
        repo_opts(opts, config)
      )

    case result do
      {:ok, {dataset, example, outcome}} -> {:ok, dataset, example, outcome}
      {:error, _reason} = error -> error
    end
  end

  # The dataset already named so in the scope, else a new one. ON CONFLICT DO NOTHING keeps
  # the transaction usable when a racing caller creates the same name first (a unique
  # violation would abort it); the row that won is then read.
  defp named_dataset(changeset, opts, config) do
    scope = Ecto.Changeset.get_field(changeset, :scope)
    name = Ecto.Changeset.get_field(changeset, :name)

    case read_named(scope, name, opts, config) do
      {:ok, dataset} ->
        {:ok, dataset}

      {:error, :not_found} ->
        insert_opts =
          repo_opts(opts, config) ++
            [
              on_conflict: :nothing,
              conflict_target: {:unsafe_fragment, "(COALESCE(scope, ''), name)"}
            ]

        case config.repo.insert(changeset, insert_opts) do
          {:ok, %Dataset{id: nil}} -> read_named(scope, name, opts, config)
          {:ok, dataset} -> {:ok, dataset}
          {:error, changeset} -> {:error, changeset}
        end
    end
  end

  defp read_named(scope, name, opts, config) do
    case visible_datasets(opts) do
      :none ->
        {:error, :not_found}

      {:ok, query} ->
        query
        |> where([d], d.name == ^name)
        |> filter_scope(scope)
        |> config.repo.one(repo_opts(opts, config))
        |> found()
    end
  end
end
