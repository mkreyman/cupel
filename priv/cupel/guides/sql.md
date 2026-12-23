# Cupel SQL (dev server only)

On a dev mount, `describe_tables` lists Cupel's tables and `query_sql` runs one read-only
`SELECT` over them. Production mounts never offer these tools.

## How query_sql runs

- `query_sql` works only when the app starts Cupel with `mcp_include_content: true`: its
  rows are span content (input, output, error, attributes). Otherwise it answers with an
  error naming that setting; `describe_tables` works either way.
- One statement per call. A second statement is refused before anything runs.
- The statement runs as a subquery
  (`SELECT left(to_json(cupel_q)::text, 8192) FROM (<your sql>) AS cupel_q LIMIT n`) in a
  read-only transaction that is rolled back, so `INSERT`, `UPDATE`, `DELETE` and DDL are
  refused by Postgres and change nothing.
- `search_path` is Cupel's schema alone, so `cupel_spans` needs no prefix.
- Because it is a subquery, only a `SELECT` (or `WITH ... SELECT`, `VALUES`) fits:
  `EXPLAIN`, `SHOW` and `SET` are syntax errors.

## What query_sql may read

- Relations: only Cupel's tables (`cupel_*`) in Cupel's schema. Cupel reads the statement's
  plan (views expanded) and refuses any other relation by name: the app's own tables,
  even in the same schema, `pg_catalog` and `information_schema`.
- Functions: only those on the list below, and only PostgreSQL's own (schema
  `pg_catalog`). Any other name called as a function (`pg_advisory_lock`,
  `pg_read_file`, `set_config`, a function of the app's) is refused by name before anything
  runs, quoted or not, schema-qualified or not, and so is the attribute form
  `(42::bigint).pg_advisory_lock`. Functions not on the list can hold locks, create
  replication slots or reset statistics past the rolled-back transaction, or read the
  server's files and settings.
  - Aggregates: `count`, `sum`, `avg`, `min`, `max`, `array_agg`, `string_agg`, `json_agg`,
    `jsonb_agg`, `json_agg_strict`, `jsonb_agg_strict`, `json_object_agg`,
    `jsonb_object_agg`, `json_object_agg_strict`, `jsonb_object_agg_strict`,
    `json_object_agg_unique`, `jsonb_object_agg_unique`, `json_object_agg_unique_strict`,
    `jsonb_object_agg_unique_strict`, `bool_and`, `bool_or`, `every`, `bit_and`, `bit_or`,
    `bit_xor`, `any_value`, `stddev`, `stddev_pop`, `stddev_samp`, `variance`, `var_pop`,
    `var_samp`, `corr`, `covar_pop`, `covar_samp`, `regr_avgx`, `regr_avgy`, `regr_count`,
    `regr_intercept`, `regr_r2`, `regr_slope`, `regr_sxx`, `regr_sxy`, `regr_syy`,
    `percentile_cont`, `percentile_disc`, `mode`, `grouping`.
  - Window: `row_number`, `rank`, `dense_rank`, `percent_rank`, `cume_dist`, `ntile`,
    `lag`, `lead`, `first_value`, `last_value`, `nth_value`.
  - Math: `abs`, `ceil`, `ceiling`, `floor`, `round`, `trunc`, `sign`, `sqrt`, `cbrt`,
    `exp`, `ln`, `log`, `log10`, `power`, `pow`, `mod`, `div`, `width_bucket`, `random`,
    `pi`, `degrees`, `radians`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`,
    `gcd`, `lcm`, `factorial`, `scale`, `min_scale`, `trim_scale`.
  - Strings: `length`, `char_length`, `character_length`, `octet_length`, `bit_length`,
    `lower`, `upper`, `initcap`, `left`, `right`, `substr`, `substring`, `position`,
    `strpos`, `replace`, `translate`, `btrim`, `ltrim`, `rtrim`, `concat`,
    `concat_ws`, `split_part`, `string_to_array`, `array_to_string`, `regexp_replace`,
    `regexp_match`, `regexp_matches`, `regexp_split_to_array`, `regexp_split_to_table`,
    `regexp_like`, `regexp_count`, `regexp_substr`, `regexp_instr`, `starts_with`,
    `reverse`, `md5`, `sha224`, `sha256`, `sha384`, `sha512`, `encode`,
    `decode`, `format`, `quote_ident`, `quote_literal`, `quote_nullable`, `to_hex`,
    `ascii`, `chr`, `overlay`, `normalize`.
  - JSON: `to_json`, `to_jsonb`, `row_to_json`, `array_to_json`, `json_build_object`,
    `jsonb_build_object`, `json_build_array`, `jsonb_build_array`, `json_object`,
    `jsonb_object`, `json_array_length`, `jsonb_array_length`, `json_each`, `jsonb_each`,
    `json_each_text`, `jsonb_each_text`, `json_extract_path`, `jsonb_extract_path`,
    `json_extract_path_text`, `jsonb_extract_path_text`, `json_object_keys`,
    `jsonb_object_keys`, `json_array_elements`, `jsonb_array_elements`,
    `json_array_elements_text`, `jsonb_array_elements_text`, `json_typeof`,
    `jsonb_typeof`, `json_strip_nulls`, `jsonb_strip_nulls`, `jsonb_pretty`, `jsonb_set`,
    `jsonb_set_lax`, `jsonb_insert`, `jsonb_path_exists`, `jsonb_path_match`,
    `jsonb_path_query`, `jsonb_path_query_array`, `jsonb_path_query_first`,
    `json_to_record`, `jsonb_to_record`, `json_to_recordset`, `jsonb_to_recordset`, and
    the SQL-standard `JSON_OBJECT`, `JSON_ARRAY`, `JSON_QUERY`, `JSON_VALUE`, `JSON_EXISTS`.
  - Dates and times: `now`, `clock_timestamp`, `statement_timestamp`,
    `transaction_timestamp`, `date_trunc`, `date_part`, `date_bin`, `extract`, `age`,
    `make_date`, `make_time`, `make_timestamp`, `make_timestamptz`, `make_interval`,
    `to_timestamp`, `to_date`, `to_char`, `to_number`, `justify_days`, `justify_hours`,
    `justify_interval`, `isfinite`, `timezone`, `date_add`, `date_subtract`,
    `generate_series`.
  - Arrays: `array_length`, `cardinality`, `array_position`, `array_positions`,
    `array_append`, `array_prepend`, `array_cat`, `array_remove`, `array_replace`,
    `array_dims`, `array_lower`, `array_upper`, `array_ndims`, `trim_array`, `unnest`,
    `generate_subscripts`.
  - Casts: `::type` and `CAST(x AS type)`, and the function forms `text`, `int2`, `int4`,
    `int8`, `float4`, `float8`, `numeric`, `bool`, `date`, `time`, `timetz`, `timestamp`,
    `timestamptz`, `interval`, `varchar`, `bpchar`, `name`, `uuid`, `jsonb`, `pg_typeof`.
  - Comparison: `COALESCE`, `NULLIF`, `GREATEST`, `LEAST`, `CASE`, `num_nulls`,
    `num_nonnulls`.
  - Settings: `current_setting`.
- Operators and types: only PostgreSQL's own. An operator defined in Cupel's schema, or a
  type whose input, cast or domain check runs a function outside `pg_catalog`, is refused
  before the statement is planned (PostgreSQL runs such code while planning).
- A name followed by `(` after `AS`, `WITH` or `RECURSIVE` is a column list, not a call
  (`generate_series(1, 3) AS g(n)`, `WITH RECURSIVE r(n) AS ...`). A later CTE's column
  list (`WITH a AS (...), b(n) AS (...)`) reads as a call to `b` and is refused: name the
  columns inside that CTE instead. `OPERATOR(...)` is refused. A `U&"..."` identifier is
  refused too.
- Text inside quotes and comments is never read as a name. A quoted identifier is one
  name whatever it holds (`"a as ("`, `"x.y"`, `"q""uote"`), and a quoted function name
  is checked like a plain one. A quoted identifier with no closing `"` is refused, and so
  is a `"` inside a table's alias (`AS "a""b"`): the plan prints that alias unquoted. The
  same name checks run again over the calls in the statement's plan, as PostgreSQL parsed
  it (a view's definition included).
- PostgreSQL evaluates some expressions while it plans the statement, before every check
  has run. An error raised then comes back as its SQLSTATE alone (`query_sql: PostgreSQL
  raised SQLSTATE 22P02 while planning the statement...`), unless it is a syntax or name
  error (SQLSTATE class 42) or an unsupported feature (0A), whose message names only what
  the statement wrote. An error raised while the rows are read keeps its message.
- `limit` (default 100, at most 500) caps the rows; `"truncated": true` means there were
  more. Aggregate in SQL instead of reading many rows.
- The app's dashboard query timeout applies: a slow query is cancelled.
- Each row is cut to 8,192 characters of its JSON text inside PostgreSQL. A row that fits
  comes back as its values; a longer one comes back as that cut text followed by "…", in
  place of its values, and `"rows_cut"` counts such rows. Select fewer or shorter columns
  (`left(input::text, 200)`) to see them whole.
- Values come back as PostgreSQL's `to_json` writes them: numbers with a fraction as exact
  strings (`"0.0125"`), whole numbers as numbers, `jsonb` as JSON, timestamps as ISO 8601
  with the session's offset, and an interval, a uuid or bytes as PostgreSQL's text.
- Functions whose output size is set by a number (`repeat`, `lpad`, `rpad`, `array_fill`)
  are not on the list: PostgreSQL folds a call on constants while planning, and the plan
  Cupel reads prints the result whole. A statement whose plan is still over 262,144 bytes
  (`||` through nested subqueries doubles a constant per level) is refused inside
  PostgreSQL before the plan is sent.

## Known limits

- A PostgreSQL error message raised while the rows are read can quote a stored value (a
  failed cast quotes the text it could not cast). Cupel cannot cut that message inside
  PostgreSQL; it cuts the tool error
  to `mcp_max_result_bytes` (default 32,768) before the agent sees it, but the whole
  message reaches the app's node first.
- Without the `query_sql_repo` option, `query_sql` runs as the app's own database user,
  guarded only by the checks above. With it, `query_sql` logs in as a role that can read
  Cupel's tables alone, and PostgreSQL refuses the rest, except what the database grants to
  `PUBLIC` (`SECURITY DEFINER` functions included, unless revoked). "permission denied for table
  cupel_..." means the developer has not granted that role the table yet. For any other table
  the refusal is the point: do not ask for a grant.

## The cupel_spans table

One row per span. Columns: `trace_id`, `span_id`, `parent_span_id` (null on the root),
`scope` (set on the root; children inherit the root's), `kind` (`llm`, `tool`, `agent`,
`chain`, `retriever`, `embedding`, `other`), `name`, `model`, `provider`, `input` and
`output` (jsonb, redacted), `input_tokens` (without the cached ones), `output_tokens`,
`cache_read_tokens`, `cache_write_tokens`, `cost` (numeric, USD),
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
