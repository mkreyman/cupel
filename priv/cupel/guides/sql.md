# Cupel SQL (dev server only)

On a dev mount, `describe_tables` lists Cupel's tables and `query_sql` runs one read-only
`SELECT` over them. Production mounts never offer these tools.

## How query_sql runs

- One statement per call. A second statement is refused before anything runs.
- The statement runs as a subquery (`SELECT * FROM (<your sql>) AS cupel_q LIMIT n`) in a
  read-only transaction that is rolled back, so `INSERT`, `UPDATE`, `DELETE` and DDL are
  refused by Postgres and change nothing.
- `search_path` is Cupel's schema, so `cupel_spans` needs no prefix.
- `limit` (default 100, at most 500) caps the rows; `"truncated": true` means there were
  more. Aggregate in SQL instead of reading many rows.
- The app's dashboard query timeout applies: a slow query is cancelled.
- Decimals come back as strings, timestamps as ISO 8601, anything else JSON cannot hold
  (an interval, raw bytes) as its Elixir `inspect` text.

## The cupel_spans table

One row per span. Columns: `trace_id`, `span_id`, `parent_span_id` (null on the root),
`scope` (set on the root; children inherit the root's), `kind` (`llm`, `tool`, `agent`,
`chain`, `retriever`, `embedding`, `other`), `name`, `model`, `provider`, `input` and
`output` (jsonb, redacted), `input_tokens`, `output_tokens`, `cost` (numeric, USD),
`status` (`ok` or `error`), `error`, `started_at` (timestamptz), `duration_us` (bigint,
microseconds), `attributes` (jsonb), `inserted_at`.

Indexes: unique `(trace_id, span_id)`, `(scope, started_at)`, `(started_at)`. Filter on
`started_at` to stay fast.

## Examples

Cost by model per day over the last week:

```sql
SELECT date_trunc('day', started_at) AS day, model,
       count(*) AS calls, sum(input_tokens) AS input_tokens,
       sum(output_tokens) AS output_tokens, sum(cost) AS cost
FROM cupel_spans
WHERE kind = 'llm' AND started_at > now() - interval '7 days'
GROUP BY 1, 2
ORDER BY 1 DESC, 6 DESC NULLS LAST
```

The 10 largest prompts, by the stored size of their input:

```sql
SELECT trace_id, span_id, name, model, input_tokens,
       octet_length(input::text) AS input_bytes, started_at
FROM cupel_spans
WHERE kind = 'llm' AND input IS NOT NULL
ORDER BY input_bytes DESC
LIMIT 10
```

A child span's scope is its root's: join the root to group children by tenant.

```sql
SELECT root.scope, sum(s.cost) AS cost
FROM cupel_spans s
JOIN cupel_spans root ON root.trace_id = s.trace_id AND root.parent_span_id IS NULL
WHERE s.kind = 'llm' AND s.started_at > now() - interval '1 day'
GROUP BY root.scope
```
