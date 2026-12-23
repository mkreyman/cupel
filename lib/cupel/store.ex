defmodule Cupel.Store do
  @moduledoc false

  # Every read and write of cupel_spans. Plain functions in the caller's process against
  # the host's repo (config.repo, in config.prefix); no state between calls.
  #
  # Scope rule: opts[:scopes] is :all (default, unrestricted) or a list of scope strings.
  # A trace's scope is its root span's scope; a span's effective scope is its own, or its
  # root's when its own is nil. With a list, list/count return only traces whose root
  # scope is in it, get_trace returns only spans whose effective scope is in it, and the
  # :model and :status filters look only at spans the viewer can see. Any other :scopes
  # value is treated as an empty list, so a bad value never widens what a viewer sees.
  #
  # Caller text Postgres would refuse (a NUL byte, invalid UTF-8; Span.text?/1, the check
  # Span.to_row applies on write) never reaches a query: such a trace_id is not found, such
  # a :model, :name or :scope filter matches nothing, and such an entry of a :scopes list or
  # of trace_totals' ids is dropped.
  #
  # Database failures come back as {:error, :timeout | :unavailable}, and a call with no
  # :config while no instance is started as {:error, :not_started}; nothing raises.

  import Ecto.Query

  alias Cupel.Config
  alias Cupel.Redactor.HashContent
  alias Cupel.Span

  @insert_timeout 15_000
  @read_timeout 5_000
  # 20 bound columns x 1,000 rows stays under Postgres's 65,535 parameters.
  @chunk_size 1_000
  @page_size 50
  @max_page_size 200
  @max_spans 2_000

  @typedoc """
  `:not_started` when no `:config` is given and no instance runs under `Cupel`;
  `:timeout` when the query ran past its timeout; `:unavailable` for any other database
  or connection failure.
  """
  @type error :: {:error, :not_started | :timeout | :unavailable}
  @type scopes :: :all | [String.t()]
  @type trace :: %{spans: [Span.t()], truncated: boolean()}

  @doc """
  Writes `spans` with `ON CONFLICT (trace_id, span_id) DO NOTHING`, in chunks of 1,000 rows,
  each idempotent, so a retry after a partial success writes only what is missing. Spans
  `Cupel.Span.to_row/1` rejects are skipped and counted as `invalid`. A chunk the database
  refuses with a data error (SQLSTATE class 22, 23 or 54) or that cannot be encoded is
  split in halves and each half written again, down to single rows, and the rows refused
  alone are counted as `invalid` too, so no row can make the writer retry a batch forever,
  and one refused row among n costs about 2 log2(n) round trips. Options: `:config` (default: the
  instance started as `Cupel`, else `{:error, :not_started}`), `:timeout` per chunk
  (default 15,000 ms).
  """
  @spec insert_all([map()], keyword()) ::
          {:ok, %{inserted: non_neg_integer(), invalid: non_neg_integer()}} | error()
  def insert_all(spans, opts \\ []) when is_list(spans) do
    {rows, invalid} = to_rows(spans)

    with [_ | _] <- rows,
         {:ok, config} <- config(opts) do
      repo_opts =
        repo_opts(opts, config, @insert_timeout) ++
          [on_conflict: :nothing, conflict_target: [:trace_id, :span_id]]

      wrap(fn ->
        {inserted, refused} = insert_chunks(rows, config.repo, repo_opts)
        {:ok, %{inserted: inserted, invalid: invalid + refused}}
      end)
    else
      [] -> {:ok, %{inserted: 0, invalid: invalid}}
      {:error, :not_started} = error -> error
    end
  end

  defp insert_chunks(rows, repo, repo_opts) do
    rows
    |> Enum.chunk_every(@chunk_size)
    |> Enum.reduce({0, 0}, fn chunk, {inserted, refused} ->
      {chunk_inserted, chunk_refused} = insert_chunk(chunk, repo, repo_opts)
      {inserted + chunk_inserted, refused + chunk_refused}
    end)
  end

  # A chunk refused with a data error is split in halves and each half written again, down
  # to the single rows refused alone, so k bad rows among n cost O(k log n) round trips, not
  # n, and a refused row fits the writer's insert deadline (hardening #12 review 3). When
  # both halves are refused too, the refusal is likely in most rows (a new CHECK constraint
  # every span breaks), so those halves go row by row: about n + 3 round trips, not the 2n
  # of bisecting to the end. Any other failure propagates to wrap/1, and the writer retries
  # the whole batch: rows an earlier half already wrote are skipped then by ON CONFLICT DO
  # NOTHING.
  defp insert_chunk(chunk, repo, repo_opts) do
    case try_insert(chunk, repo, repo_opts) do
      {:ok, count} -> {count, 0}
      :refused -> bisect(chunk, repo, repo_opts)
    end
  end

  defp try_insert(chunk, repo, repo_opts) do
    {count, _} = repo.insert_all(Span, chunk, repo_opts)
    {:ok, count}
  rescue
    e -> if data_error?(e), do: :refused, else: reraise(e, __STACKTRACE__)
  end

  defp bisect([_row], _repo, _repo_opts), do: {0, 1}

  defp bisect(chunk, repo, repo_opts) do
    {left, right} = Enum.split(chunk, div(length(chunk), 2))

    case {try_insert(left, repo, repo_opts), try_insert(right, repo, repo_opts)} do
      {{:ok, l}, {:ok, r}} ->
        {l + r, 0}

      {{:ok, l}, :refused} ->
        add({l, 0}, bisect(right, repo, repo_opts))

      {:refused, {:ok, r}} ->
        add(bisect(left, repo, repo_opts), {r, 0})

      {:refused, :refused} ->
        add(row_by_row(left, repo, repo_opts), row_by_row(right, repo, repo_opts))
    end
  end

  defp row_by_row(rows, repo, repo_opts) do
    Enum.reduce(rows, {0, 0}, fn row, acc ->
      case try_insert([row], repo, repo_opts) do
        {:ok, count} -> add(acc, {count, 0})
        :refused -> add(acc, {0, 1})
      end
    end)
  end

  defp add({inserted_a, refused_a}, {inserted_b, refused_b}),
    do: {inserted_a + inserted_b, refused_a + refused_b}

  # A refusal that depends on the rows, not on the database's health: data exceptions
  # (class 22), integrity violations (23), program limits such as an index row or jsonb
  # depth past its limit (54), and a value the driver cannot encode.
  defp data_error?(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2), _::binary>>}}),
    do: class in ["22", "23", "54"]

  defp data_error?(%DBConnection.EncodeError{}), do: true
  defp data_error?(%Jason.EncodeError{}), do: true
  defp data_error?(_), do: false

  @doc """
  Lists root spans (one per trace), newest first (`started_at` then `id`, descending).

  Options: `:config`, `:scopes` (default `:all`), `:limit` (default 50, at most 200),
  `:offset` (default 0), `:timeout` (default 5,000 ms), and the filters `:scope` (the
  root's scope), `:from` (inclusive) and `:to` (exclusive) on the root's `started_at`,
  `:model` (some visible span of the trace used it) and `:status` (`:error` when some
  visible span errored, `:ok` when none did) and `:name` (the root's name contains it,
  case-insensitively). A filter given as `nil` is not applied; a `:model`, `:name` or
  `:scope` string that is not valid UTF-8 or holds a NUL byte matches nothing.
  """
  @spec list_traces(keyword()) :: {:ok, [Span.t()]} | error()
  def list_traces(opts \\ []) do
    with :ok <- text_filters(opts),
         {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      query =
        opts
        |> traces_query(scopes)
        |> order_by([span: s], desc: s.started_at, desc: s.id)
        |> limit(^limit(opts))
        |> offset(^offset(opts))

      wrap(fn -> {:ok, config.repo.all(query, repo_opts(opts, config, @read_timeout))} end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Counts the traces `list_traces/1` matches with the same filters and scopes, ignoring
  `:limit` and `:offset`.
  """
  @spec count_traces(keyword()) :: {:ok, non_neg_integer()} | error()
  def count_traces(opts \\ []) do
    with :ok <- text_filters(opts),
         {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      query = opts |> traces_query(scopes) |> select([span: s], count(s.id))
      wrap(fn -> {:ok, config.repo.one(query, repo_opts(opts, config, @read_timeout))} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  @doc """
  Returns the spans of `trace_id` the viewer can see, in start order (`started_at` then
  `id`, ascending), as `{:ok, %{spans: spans, truncated: truncated}}`, or
  `{:error, :not_found}` when there is none, or when `trace_id` is not valid UTF-8 or holds
  a NUL byte (no stored trace can have such an id).

  At most `:max_spans` spans (default 2,000) are read, so one runaway trace never loads
  unbounded rows; `truncated` is true when the trace has more visible spans than that, and
  `spans` then holds the first `:max_spans` in start order. Options: `:config`, `:scopes`,
  `:max_spans`, `:timeout`, and `:content` (default `true`): with `false` the content
  columns (`input`, `output`, `error`, `attributes`) are not read and each span keeps the
  schema default for them (`nil`, `attributes` `%{}`), so a tree of 2,000 spans never
  carries their content (hardening #11 item 18); `get_span/3` reads one span whole. With
  `:errors` the same columns are left out except `error`, which is cut to its first 1,000
  characters, so a list can still say why each span failed.
  """
  @spec get_trace(String.t(), keyword()) :: {:ok, trace()} | {:error, :not_found} | error()
  def get_trace(trace_id, opts \\ [])

  def get_trace(trace_id, opts) when is_binary(trace_id) do
    with :ok <- text(trace_id),
         {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      {content?, opts} = Keyword.pop(opts, :content, true)

      query =
        from(s in Span,
          as: :span,
          where: s.trace_id == ^trace_id,
          order_by: [asc: s.started_at, asc: s.id]
        )
        |> visible_spans(scopes)
        |> span_columns(content?)
        # One row past the cap tells a full trace from a truncated one.
        |> limit(^(max_spans(opts) + 1))

      wrap(fn ->
        query
        |> config.repo.all(repo_opts(opts, config, @read_timeout))
        |> found(max_spans(opts))
      end)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  def get_trace(_trace_id, _opts), do: {:error, :not_found}

  defp found([], _max), do: {:error, :not_found}

  defp found(spans, max) do
    {kept, rest} = Enum.split(spans, max)
    {:ok, %{spans: kept, truncated: rest != []}}
  end

  @typedoc "One trace's totals over the spans the viewer can see."
  @type totals :: %{
          models: [String.t()],
          total_tokens: non_neg_integer(),
          cost: Decimal.t() | nil,
          unpriced_calls: non_neg_integer(),
          error?: boolean()
        }

  @doc """
  Totals per trace for `trace_ids` (a page of at most a few hundred), in one grouped query
  over the spans the viewer can see (`:scopes`, as `get_trace/2`): the distinct models in
  name order, every token counted (input, output and prompt-cache), the summed cost (`nil`
  when every visible span's cost is `nil`), how many spans with tokens have no cost and so are
  missing from that sum, and whether any visible span errored. A trace with no visible span is
  absent from the map, and so is an id that is not valid UTF-8 or holds a NUL byte.
  Options: `:config`, `:scopes`, `:timeout`.
  """
  @spec trace_totals([String.t()], keyword()) :: {:ok, %{String.t() => totals()}} | error()
  def trace_totals(trace_ids, opts \\ []) when is_list(trace_ids) do
    case Enum.filter(trace_ids, &Span.text?/1) do
      [] -> {:ok, %{}}
      ids -> totals(ids, opts)
    end
  end

  defp totals(trace_ids, opts) do
    with {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      query =
        from(s in Span,
          as: :span,
          where: s.trace_id in ^trace_ids,
          group_by: s.trace_id,
          select: {
            s.trace_id,
            fragment("array_agg(DISTINCT ?) FILTER (WHERE ? IS NOT NULL)", s.model, s.model),
            type(
              sum(
                coalesce(s.input_tokens, 0) + coalesce(s.output_tokens, 0) +
                  coalesce(s.cache_read_tokens, 0) + coalesce(s.cache_write_tokens, 0)
              ),
              :integer
            ),
            sum(s.cost),
            filter(
              count(s.id),
              is_nil(s.cost) and
                (s.input_tokens > 0 or s.output_tokens > 0 or s.cache_read_tokens > 0 or
                   s.cache_write_tokens > 0)
            ),
            fragment("bool_or(?)", s.status == ^:error)
          }
        )
        |> visible_spans(scopes)

      wrap(fn ->
        rows = config.repo.all(query, repo_opts(opts, config, @read_timeout))
        {:ok, Map.new(rows, &totals_row/1)}
      end)
    else
      :none -> {:ok, %{}}
      {:error, :not_started} = error -> error
    end
  end

  defp totals_row({trace_id, models, tokens, cost, unpriced, error?}) do
    {trace_id,
     %{
       models: Enum.sort(models || []),
       total_tokens: tokens || 0,
       cost: cost,
       unpriced_calls: unpriced,
       error?: error? == true
     }}
  end

  @typedoc "One group of LLM spans in `usage/1`."
  @type usage_row :: %{
          group: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          cost: Decimal.t() | nil,
          unpriced_calls: non_neg_integer(),
          p95_ms: float() | nil
        }

  @usage_groups 100

  @doc """
  Token use and cost of the viewer's visible spans of kind `:llm`, in one grouped query:
  per group the calls, errors, input, output and prompt-cache tokens, summed cost (`nil`
  when no span of the group has one), how many calls with tokens are missing from it because
  they have no cost, and the 95th percentile duration in ms, ordered by cost (highest
  first, unpriced last) then calls, at most 100 groups.

  Options: `:config`, `:scopes` (as `get_trace/2`: a span's effective scope is its own or
  its root's), `:from` (inclusive, on the span's `started_at`), `:group_by` (`:model`
  (default), `:name`, `:scope`, the effective scope, or `{:attribute, key}` with a key of
  `Cupel.Redactor.HashContent.groupable_attributes/0`, the span's attribute as text) and
  `:timeout`.
  """
  @spec usage(keyword()) :: {:ok, [usage_row()]} | error()
  def usage(opts \\ []) do
    with {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      group_by = Keyword.get(opts, :group_by, :model)
      group = usage_group(group_by)

      # The join comes first: the :scope group and the scopes filter name its binding.
      query =
        from(s in Span, as: :span)
        |> join_root(group_by == :scope or scopes != :all)
        |> where([span: s], s.kind == ^:llm)
        |> group_by(^[group])
        |> order_by([span: s], desc_nulls_last: sum(s.cost), desc: count(s.id))
        |> limit(@usage_groups)
        |> select(^usage_select(group))
        |> filter_span_from(opts[:from])
        |> restrict_effective(scopes)

      wrap(fn -> {:ok, config.repo.all(query, repo_opts(opts, config, @read_timeout))} end)
    else
      :none -> {:ok, []}
      {:error, :not_started} = error -> error
    end
  end

  # A select map of dynamics: Ecto accepts a dynamic only at the top level of a select.
  defp usage_select(group) do
    %{
      group: group,
      calls: dynamic([span: s], count(s.id)),
      errors: dynamic([span: s], filter(count(s.id), s.status == ^:error)),
      input_tokens: dynamic([span: s], type(sum(coalesce(s.input_tokens, 0)), :integer)),
      output_tokens: dynamic([span: s], type(sum(coalesce(s.output_tokens, 0)), :integer)),
      cache_read_tokens:
        dynamic([span: s], type(sum(coalesce(s.cache_read_tokens, 0)), :integer)),
      cache_write_tokens:
        dynamic([span: s], type(sum(coalesce(s.cache_write_tokens, 0)), :integer)),
      cost: dynamic([span: s], sum(s.cost)),
      unpriced_calls:
        dynamic(
          [span: s],
          filter(
            count(s.id),
            is_nil(s.cost) and
              (s.input_tokens > 0 or s.output_tokens > 0 or s.cache_read_tokens > 0 or
                 s.cache_write_tokens > 0)
          )
        ),
      p95_ms:
        dynamic(
          [span: s],
          type(
            fragment("percentile_cont(0.95) WITHIN GROUP (ORDER BY ?) / 1000.0", s.duration_us),
            :float
          )
        )
    }
  end

  # The trace root's scope, a lateral lookup per span, is joined only when the effective
  # scope is read: grouped by it, or filtered by a scopes list (G9).
  defp join_root(query, false), do: query

  defp join_root(query, true) do
    join(query, :left_lateral, [span: s], r in subquery(root_scope()), as: :root, on: true)
  end

  defp usage_group(:name), do: dynamic([span: s], s.name)
  defp usage_group(:scope), do: dynamic([span: s, root: r], coalesce(s.scope, r.scope))

  # One clause per allowed key, the key a literal in the SQL: as a parameter it would be
  # bound once in the select and once in the GROUP BY, which Postgres reads as two
  # different expressions. A key off the list matches no clause, so a hashed value is never
  # a group label.
  for key <- HashContent.groupable_attributes() do
    defp usage_group({:attribute, unquote(key)}),
      do: dynamic([span: s], fragment(unquote("? ->> '#{key}'"), s.attributes))
  end

  defp usage_group(:model), do: dynamic([span: s], s.model)

  defp filter_span_from(query, %DateTime{} = from),
    do: where(query, [span: s], s.started_at >= ^from)

  defp filter_span_from(query, _), do: query

  defp restrict_effective(query, :all), do: query

  defp restrict_effective(query, scopes),
    do: where(query, [span: s, root: r], coalesce(s.scope, r.scope) in ^scopes)

  # The scope of the trace's root (the earliest span with no parent), for a lateral join.
  defp root_scope do
    from(r in Span,
      where: r.trace_id == parent_as(:span).trace_id and is_nil(r.parent_span_id),
      order_by: [asc: r.started_at, asc: r.id],
      limit: 1,
      select: %{scope: r.scope}
    )
  end

  ## Queries

  defp traces_query(opts, scopes) do
    from(s in Span, as: :span, where: is_nil(s.parent_span_id))
    |> restrict_roots(scopes)
    |> filter_root_scope(opts[:scope])
    |> filter_from(opts[:from])
    |> filter_to(opts[:to])
    |> filter_model(opts[:model], scopes)
    |> filter_status(opts[:status], scopes)
    |> filter_name(opts[:name])
  end

  # The root's name contains `name`, case-insensitively; LIKE's wildcards and its escape
  # character in the search text match themselves.
  defp filter_name(query, name) when is_binary(name) and name != "" do
    pattern = "%" <> String.replace(name, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
    where(query, [span: s], ilike(s.name, ^pattern))
  end

  defp filter_name(query, _), do: query

  defp restrict_roots(query, :all), do: query
  defp restrict_roots(query, scopes), do: where(query, [span: s], s.scope in ^scopes)

  defp filter_root_scope(query, scope) when is_binary(scope),
    do: where(query, [span: s], s.scope == ^scope)

  defp filter_root_scope(query, _), do: query

  defp filter_from(query, %DateTime{} = from), do: where(query, [span: s], s.started_at >= ^from)
  defp filter_from(query, _), do: query

  defp filter_to(query, %DateTime{} = to), do: where(query, [span: s], s.started_at < ^to)
  defp filter_to(query, _), do: query

  defp filter_model(query, model, scopes) when is_binary(model) do
    spans = scopes |> trace_spans() |> where([c], c.model == ^model)
    where(query, exists(subquery(spans)))
  end

  defp filter_model(query, _, _), do: query

  defp filter_status(query, :error, scopes),
    do: where(query, exists(subquery(errored_spans(scopes))))

  defp filter_status(query, :ok, scopes),
    do: where(query, not exists(subquery(errored_spans(scopes))))

  defp filter_status(query, _, _), do: query

  defp errored_spans(scopes), do: scopes |> trace_spans() |> where([c], c.status == ^:error)

  # The spans of the outer root's trace that the viewer can see. The outer root's scope is
  # already in the list, so a child's effective scope is COALESCE(child.scope, root.scope).
  defp trace_spans(:all) do
    from(c in Span, where: c.trace_id == parent_as(:span).trace_id, select: 1)
  end

  defp trace_spans(scopes) do
    from(c in Span,
      where: c.trace_id == parent_as(:span).trace_id,
      where: coalesce(c.scope, parent_as(:span).scope) in ^scopes,
      select: 1
    )
  end

  defp visible_spans(query, :all), do: query

  # The root is found with a lateral join on the same trace (the earliest span with no
  # parent), so a trace with no stored root leaves its nil-scope spans hidden.
  defp visible_spans(query, scopes) do
    from(s in query,
      left_lateral_join: r in subquery(root_scope()),
      on: true,
      where: coalesce(s.scope, r.scope) in ^scopes
    )
  end

  ## Options

  defp config(opts) do
    case Keyword.get(opts, :config) do
      %Config{} = config -> {:ok, config}
      _ -> default_config()
    end
  end

  defp default_config do
    case Config.fetch(Cupel) do
      {:ok, config} -> {:ok, config}
      :error -> {:error, :not_started}
    end
  end

  # :none when a :model, :name or :scope filter is text no stored span can hold, so the read
  # answers with nothing and binds no value Postgres would refuse.
  defp text_filters(opts) do
    if Enum.all?([:model, :name, :scope], &(not is_binary(opts[&1]) or Span.text?(opts[&1]))),
      do: :ok,
      else: :none
  end

  defp text(value), do: if(Span.text?(value), do: :ok, else: :none)

  # :none when the viewer can see no scope at all, so the read answers without a query.
  defp visible_scopes(opts) do
    case scopes(opts) do
      [] -> :none
      scopes -> {:ok, scopes}
    end
  end

  defp scopes(opts) do
    case Keyword.get(opts, :scopes, :all) do
      :all ->
        :all

      # An entry Postgres would refuse as text names no stored scope, so it is dropped.
      scopes when is_list(scopes) ->
        if Enum.all?(scopes, &is_binary/1), do: Enum.filter(scopes, &Span.text?/1), else: []

      _ ->
        []
    end
  end

  defp limit(opts) do
    case Keyword.get(opts, :limit) do
      n when is_integer(n) and n > 0 -> min(n, @max_page_size)
      _ -> @page_size
    end
  end

  defp max_spans(opts) do
    case Keyword.get(opts, :max_spans) do
      n when is_integer(n) and n > 0 -> n
      _ -> @max_spans
    end
  end

  defp offset(opts) do
    case Keyword.get(opts, :offset) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  # The caller's options other than the Store's own go through to the repo (a real Ecto
  # repo ignores unknown ones but refuses query keys such as :limit; the test repos read
  # :raise), with the instance's prefix. Cupel's queries are not logged (an insert's
  # parameters are span content) and carry telemetry_options: [cupel: true], so a host's
  # Ecto telemetry handler (opentelemetry_ecto among them) can tell them from its own
  # (hardening #11 item 6).
  @store_opts [
    :config,
    :scopes,
    :scope,
    :from,
    :to,
    :model,
    :status,
    :name,
    :limit,
    :offset,
    :max_spans,
    :group_by
  ]

  defp repo_opts(opts, config, default_timeout) do
    opts
    |> Keyword.drop(@store_opts)
    |> Keyword.put(:prefix, config.prefix)
    |> Keyword.put_new(:timeout, default_timeout)
    |> Keyword.put_new(:log, false)
    |> Keyword.put_new(:telemetry_options, cupel: true)
  end

  defp to_rows(spans) do
    {rows, invalid} =
      Enum.reduce(spans, {[], 0}, fn span, {rows, invalid} ->
        case Span.to_row(span) do
          {:ok, row} -> {[row | rows], invalid}
          {:error, _} -> {rows, invalid + 1}
        end
      end)

    {Enum.reverse(rows), invalid}
  end

  ## Errors

  @doc false
  # Runs `fun` (raw SQL against an instance's repo, as the MCP dev tools do) with the
  # store's error rule: a timeout is {:error, :timeout}, any other database or connection
  # failure {:error, :unavailable}.
  @spec guard((-> result)) :: result | {:error, :timeout | :unavailable} when result: term()
  def guard(fun), do: wrap(fun)

  # db_connection 2.10.3 / postgrex 0.23.1: a query past its :timeout makes the pool
  # disconnect and Postgrex cancel the statement, so the caller sees a Postgrex.Error with
  # code :query_canceled (a statement_timeout gives the same code); on an owned (sandbox)
  # connection it sees a ConnectionError saying the client "timed out because it ...
  # checked out the connection", and a query whose :timeout passes before the pool hands it
  # a connection sees one saying the "deadline reached while in queue" (since 2.10.3).
  # Every other connection or Postgres error is :unavailable,
  # and so is a repo that is not started. A value the driver cannot encode
  # (DBConnection.EncodeError), a parameter Ecto cannot cast (Ecto.Query.CastError) and a
  # sandbox or pool with no connection for this process (DBConnection.OwnershipError) are
  # :unavailable too (G10), so no public read or write raises on them.
  defp wrap(fun) do
    fun.()
  rescue
    e in DBConnection.ConnectionError ->
      if e.message =~ ~r/timed out because it|deadline reached while in queue/,
        do: {:error, :timeout},
        else: {:error, :unavailable}

    e in Postgrex.Error ->
      case e do
        %{postgres: %{code: :query_canceled}} -> {:error, :timeout}
        _ -> {:error, :unavailable}
      end

    _ in [DBConnection.EncodeError, Ecto.Query.CastError, DBConnection.OwnershipError] ->
      {:error, :unavailable}

    e in RuntimeError ->
      if String.starts_with?(e.message, "could not lookup Ecto repo"),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  ## One span (hardening #11 item 18)

  @doc """
  Returns the span `span_id` of `trace_id`, with every column, when the viewer can see it
  (`:scopes`, as `get_trace/2`), else `{:error, :not_found}`; an id that is not valid
  UTF-8 or holds a NUL byte is not found. Options: `:config`, `:scopes`, `:timeout`.
  """
  @spec get_span(String.t(), String.t(), keyword()) ::
          {:ok, Span.t()} | {:error, :not_found} | error()
  def get_span(trace_id, span_id, opts \\ [])

  def get_span(trace_id, span_id, opts) when is_binary(trace_id) and is_binary(span_id) do
    with :ok <- text(trace_id),
         :ok <- text(span_id),
         {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      query =
        from(s in Span, as: :span, where: s.trace_id == ^trace_id and s.span_id == ^span_id)
        |> visible_spans(scopes)
        |> limit(1)

      wrap(fn -> query |> config.repo.one(repo_opts(opts, config, @read_timeout)) |> one() end)
    else
      :none -> {:error, :not_found}
      {:error, :not_started} = error -> error
    end
  end

  def get_span(_trace_id, _span_id, _opts), do: {:error, :not_found}

  defp one(nil), do: {:error, :not_found}
  defp one(span), do: {:ok, span}

  ## Capped trace count (hardening #11 item 20)

  @count_cap 10_000

  @doc """
  Counts the traces `list_traces/1` matches, as `count_traces/1` does, but stops past
  `:cap` (default 10,000): the answer is at most `cap + 1`, and `cap + 1` means "more than
  `cap`". The count reads at most `cap + 1` roots (a `LIMIT` subquery), so a busy day never
  makes it scan every root. Options: those of `count_traces/1`, and `:cap`.
  """
  @spec count_traces_capped(keyword()) :: {:ok, non_neg_integer()} | error()
  def count_traces_capped(opts \\ []) do
    with :ok <- text_filters(opts),
         {:ok, scopes} <- visible_scopes(opts),
         {:ok, config} <- config(opts) do
      roots =
        opts
        |> traces_query(scopes)
        |> select([span: s], s.id)
        |> limit(^(count_cap(opts) + 1))

      query = from(r in subquery(roots), select: count())
      repo_opts = repo_opts(Keyword.delete(opts, :cap), config, @read_timeout)
      wrap(fn -> {:ok, config.repo.one(query, repo_opts)} end)
    else
      :none -> {:ok, 0}
      {:error, :not_started} = error -> error
    end
  end

  defp count_cap(opts) do
    case Keyword.get(opts, :cap) do
      n when is_integer(n) and n > 0 -> n
      _ -> @count_cap
    end
  end

  @content_columns [:input, :output, :error, :attributes]

  defp span_columns(query, false) do
    columns = Span.__schema__(:fields) -- @content_columns
    select(query, [span: s], struct(s, ^columns))
  end

  defp span_columns(query, :errors) do
    columns = Span.__schema__(:fields) -- @content_columns

    query
    |> select([span: s], struct(s, ^columns))
    |> select_merge([span: s], %{error: fragment("left(?, 1000)", s.error)})
  end

  defp span_columns(query, _content?), do: query
end
