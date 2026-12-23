# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `Cupel.annotate/1` takes `:error` and `:status`, so a client that returns
  `{:error, reason}` can mark its span failed without raising; `status: :ok` clears an
  earlier failure. An `:error` or `:status` of `:ok` or `:error` no longer lands in the
  attributes (#14).
- Prompt-cache tokens: the span fields `:cache_read_tokens` and `:cache_write_tokens`, the
  optional `:cache_read` and `:cache_write` prices, and both counts in the dashboard, the MCP
  tools and trace totals. A summed cost that leaves calls out says so (`unpriced_calls` over
  MCP, a `+` in the trace list). A span with cached tokens and no price for them has a blank cost
  and one warning. The OpenTelemetry exporter reads both counts and takes them out of
  `input_tokens`, which used to include them, and it now keeps `gen_ai.operation.name` in the
  attributes. **Needs `Cupel.Migration.up(version: 4)`**
  before this release starts: without its two columns no span is stored (#17).
- The MCP tool `usage_summary` groups by `attribute:<key>` for the attributes that name a call
  and that `HashContent` leaves readable, such as `gen_ai.operation.name` (#17).
- README: how to record a failed call, usage from a stream, and prices (#17).
- The option `query_sql_repo:` gives the dev tool `query_sql` a database login of its own, a
  role that can read Cupel's tables only, so PostgreSQL enforces the limit that Cupel's checks
  alone did. It is optional; without it nothing changes. A login that can do more is refused
  (#10).
- Evals are marked experimental in the README and the module docs: no host application has used
  them yet (#19). The README says why a host that hashes or drops content cannot build datasets
  from its traces. `SECURITY.md` ships in the package and the docs (#18).
- `{Cupel, repo: MyApp.Repo}` child spec and `Cupel.Config`, which validates every option at
  start and names the bad one (US-1.1).
- `cupel_dashboard "/cupel", resolver: MyApp.CupelResolver` mounts the dashboard in the
  host router; the `Cupel.Resolver` behaviour decides who may view and which scopes they
  see, failing closed (`[:cupel, :resolver, :error]`) when it raises or answers outside its
  contract. Refused viewers get a 403 page. The dashboard ships its own prebuilt CSS and JS,
  and `mix dev` runs a demo host on port 4040 (US-1.10).
- `Cupel.Migration.up/1` and `down/1`: a versioned, idempotent migration the host calls from
  its own migration, creating `cupel_spans` and its indexes; the installed version is the
  table comment (`Cupel.Migration.migrated_version!/2`). `Cupel.Span` and `Span.to_row/1`,
  the one check that turns a span map into a row (US-1.2).
- `Cupel.Redactor` behaviour, the `:redactors` option and the built-in redactors
  `Cupel.Redactor.DropKeys`, `Cupel.Redactor.Mask` and `Cupel.Redactor.HashContent`; a
  failing redactor fails the span instead of letting it through unredacted, and an instance
  started with no redactor logs one warning (US-1.4).
- `Cupel.Store`: idempotent chunked `insert_all/2`, paginated `list_traces/1` and
  `count_traces/1` with scope, time, model and status filters, and `get_trace/2`, which
  returns at most `:max_spans` spans (default 2,000) and says when it truncated; a viewer's
  `:scopes` restrict every read, and database failures return `{:error, :timeout}` or
  `{:error, :unavailable}` instead of raising, and a call with no `:config` while no
  instance is started returns `{:error, :not_started}` (US-1.3).
- `Cupel.Writer`: one buffered writer per instance that redacts each span once, inserts in
  batches (100 spans or 1 s), retries with jittered backoff (`Cupel.Backoff`), drops the
  oldest spans past its 10,000-span bound, and drains on shutdown; `Writer.enqueue/2` never
  waits and never raises. Options `writer_batch_size`, `writer_flush_interval_ms`,
  `writer_buffer_size`, `writer_insert_timeout_ms`, `writer_backoff_min_ms` and
  `writer_backoff_max_ms` (US-1.5).
- `Cupel.trace/3`, `Cupel.span/3`, `Cupel.annotate/1` and `Cupel.record_llm_call/1`: spans
  built in the calling process and sent to the instance's writer without waiting; a raise,
  throw or exit is recorded as an error span and propagates unchanged; scope and instance
  are inherited from the parent span, and `Cupel.Context.attach/1` carries the trace into
  a Task (US-1.6).
- `:prices` option (USD per 1M input and output tokens per model) and `Cupel.Cost`: the
  writer sets each LLM span's cost after redaction, leaves it blank for an unpriced model,
  and logs `No price for model "X": cost is blank.` once per model (US-1.8).
- Retention: each instance runs a pruner that deletes spans older than `:retention`
  (default 30 days) every `:prune_interval`, at most 5,000 rows per statement, locking with
  `FOR UPDATE SKIP LOCKED` so several nodes prune together safely, and reports each run as
  `[:cupel, :pruner, :run]` (US-1.9).
- The trace list at the dashboard's mount root: one row per trace with its models, status,
  tokens, cost, latency, start time and scope, counted over the viewer's scopes only;
  filters for scope, model, status, time range and name kept in the URL; 50 per page; empty
  states that tell "nothing recorded yet" from "nothing matches" from "nothing recent"; the
  no-redactor banner; and a flash that keeps the last rows when the database is slow or
  unreachable. At phone width each trace is a card. `Cupel.Store` gains a `:name` filter
  and `trace_totals/2`; `mix dev` installs Cupel's tables and seeds demo traces (US-1.11).
- The trace detail screen at `<mount>/traces/:trace_id`: the trace's spans as a tree that
  collapses on the client, and a panel for the selected span (kept in the URL) with its
  model, tokens, cost, duration, error, and its input and output as messages or JSON, each
  field cut at 100 KB with a note. With nothing selected the panel shows the first span
  that failed, else the root. A trace outside the viewer's scopes looks exactly like one
  that never existed, and a slow or unreachable database shows a flash instead (US-1.12).
- `Cupel.OpenTelemetry.Exporter`, an OpenTelemetry traces exporter that stores GenAI and
  OpenInference spans (ReqLLM, LangChain, agent_obs) as Cupel spans through the instance's
  writer, with the scope read from a configurable attribute (`"cupel.scope"`). It compiles
  only when the host has `:opentelemetry`; a record it cannot map is skipped and reported
  as `[:cupel, :internal_error]` (US-1.7).
- Crash isolation: `{Cupel, opts}` is a `:transient` supervisor with id `{Cupel, name}`;
  the writer, task supervisor and pruner run in a work tree (`:max_restarts` 3 in
  `:max_seconds` 5) that `Cupel.Guardian` restarts with backoff (`:restart_backoff_min_ms`
  1 s to `:restart_backoff_max_ms` 5 min, reset after `:restart_stable_ms` 60 s up),
  reporting `[:cupel, :tree, :down]` and `[:cupel, :tree, :up]`, so a fault in Cupel never
  spends the host's restart intensity. `trace/3`, `span/3`, `annotate/1`,
  `record_llm_call/1` and `Writer.enqueue/2` never raise from Cupel's own code and report
  `[:cupel, :internal_error]`; enqueue drops a span over `:max_span_bytes` (1 MiB) as
  `:too_large` and refuses a writer over `:max_writer_bytes` (256 MiB) as `:overloaded`;
  the writer truncates input, output and attributes past `:max_field_bytes` (64 KiB) after
  redaction, and drops its oldest buffered spans as `:buffer_full` while the bytes it
  counts for them (`:erlang.external_size/1`, so off-heap binaries included) exceed the
  `:max_writer_bytes` option (US-1.18).
- `cupel_mcp "/cupel/mcp", resolver: R`: an MCP endpoint (2025-06-18, Streamable HTTP POST,
  no sessions) with the tools `search_traces`, `get_trace` and `usage_summary`, gated by
  the dashboard's resolver and scopes. Results are capped at `:mcp_max_result_bytes`
  (32 KiB), content is left out unless `:mcp_include_content` is true, store errors are
  tool errors, and each call emits `[:cupel, :mcp, :call]`. `Cupel.Store.usage/1` gives
  calls, errors, tokens, cost and p95 per model, name or scope (US-1.19).
- MCP `load_guide` on every mount, serving the markdown guides shipped in
  `priv/cupel/guides` (`traces`, `evals`; `sql` on a dev mount only). On a mount that
  admits viewers through `allow_dev: true` in `:dev`, `describe_tables` lists Cupel's
  tables with their columns and indexes and `query_sql` runs one `SELECT` (at most 500
  rows, default 100) in a rolled-back `READ ONLY` transaction with the instance's
  `statement_timeout` and `search_path`; any other mount refuses both.
  `mix cupel.gen.skill [--force]` writes `.claude/skills/cupel/SKILL.md` with the same
  guides (US-1.21).
- Migration version 2 (`Cupel.Migration.up(version: 2)` in a second host migration):
  `cupel_datasets`, `cupel_examples`, `cupel_experiments` and `cupel_results`, idempotent,
  with `down(version: 2)` removing only those tables. `Cupel.Datasets`: datasets with a
  name unique per scope, paginated `list_datasets/1` (with example counts) and
  `count_datasets/1`, `get_dataset/2`, `get_dataset_by_name/3`, `add_example/3`,
  paginated `list_examples/2` and `count_examples/2`, `delete_example/2`, and
  `copy_span_to_dataset/4`, which copies a stored span's input and output into a dataset
  once (a repeat or a racing copy returns the existing example) and only into a dataset of
  the span's scope. Every function honours the viewer's `:scopes` and returns
  `{:error, :timeout}` or `{:error, :unavailable}` instead of raising (US-1.13).
- Evals: `Cupel.Evals.run/4` runs a task over a dataset's examples (at most
  `eval_concurrency`, 4, at once; each killed after `eval_timeout_ms`, 60 s, covering task
  and scorers) and stores one result per example as it finishes, so an error, raise, exit
  or timeout never stops the run and running again with the same name resumes it; two
  overlapping runs store each example once. `Cupel.Evals.summary/2` (counts and the mean
  per scorer), `Cupel.Evals.score_example/3`, the `[:cupel, :eval, :example]` event, the
  `Cupel.Scorer` behaviour and the built-in `Cupel.Scorers.ExactMatch`, `Contains` and
  `JsonMatch`. Hosts declare evals with `use Cupel.Eval, dataset: ..., scorers: [...],
  task_version: ...` (options checked at compile time) and run them with
  `mix cupel.eval MyApp.SomeEval [--name N] [--concurrency C] [--timeout MS]` (US-1.14).
  Two scorers with the same name are refused, by `run/4` and at compile time, since the
  second would overwrite the first one's score; `score_example/3` returns `{:ok, scores}` and
  refuses such a list, or an entry that is not a scorer, the same way.
- `Cupel.Scorers.Judge`: an LLM-judge scorer over a host-supplied `judge_fn`, with a rubric
  whose `{{input}}`, `{{expected}}` and `{{output}}` are filled in one pass; parses
  `{"score": 0..1, "reason": ...}` from a bare, fenced or chatty answer, kills a judge
  that does not answer within 30 s, and turns a judge error, raise, throw or exit into a
  score error without failing the result. No dependency is added (US-1.15).
- Datasets screens: `<mount>/datasets` lists the datasets the viewer's scopes allow, 50 a
  page, and `<mount>/datasets/:id` shows a dataset's examples, deletes one added by
  mistake, and "Run experiment" shows the `use Cupel.Eval` line and the `mix cupel.eval`
  command with copy buttons. On the trace detail screen, "Add to dataset" copies the
  selected span into a dataset of its scope, or into a new one named in the form; a repeat
  adds nothing. A "Datasets" link joins the navigation (US-1.16).
- The experiments screens: `/experiments` lists the experiments the viewer's scopes allow,
  newest first, 50 per page, with a dataset filter; `/experiments/:id` shows the summary
  over all results, the run status (Finished, Running, or Stopped after 5 minutes with no
  new result, re-read every 2 s while Running) and the results 50 per page with each
  scorer's score and reason; `/experiments/compare?a=&b=` puts two experiments of one
  dataset side by side with B - A per example and per mean, and refuses two datasets.
  Comparing needs a screen 1024 px wide. New reads `Cupel.Evals.list_experiments/1`,
  `count_experiments/1`, `get_experiment/2`, `list_results/2`, `count_results/2` and
  `compare/3`; `summary/2` also returns `finished_at` and `stalled` (option
  `:stopped_after`), measured with the database's clock (US-1.17).
- MCP eval tools on every mount: `list_datasets`, `add_span_to_dataset` (copies a stored
  span into a dataset by id, or by name in the span's own scope, creating it when absent;
  a repeat returns the existing example), `list_experiments`, `experiment_summary` and
  `compare_experiments`, which by default returns only the examples where some scorer's
  score differs (at most `limit`, 20 by default, 50 at most). One call scans at most 995
  examples; `next_after` is set when the dataset continues past the scan, and passing it
  back as `after` resumes there. Example content, stored error text and scorer details
  follow `mcp_include_content`. Tool arguments may now be booleans. The `evals` guide
  describes the loop, and `initialize` points to it (US-1.20).

### Fixed

- `Cupel.Datasets.add_example/3` refuses a struct (a date, time or decimal) or an explicit
  `nil` as `input`, `expected` or `metadata` with `{:error, changeset}`, so a dataset never
  holds a row it cannot read back; a dataset deleted while a span is copied into it is
  `{:error, :not_found}` (review #7, findings 1 to 3).
- An eval run stores a task's or a scorer's error message that holds a NUL byte or invalid
  UTF-8 with those bytes replaced, instead of failing the insert or raising; the judge's
  reason gets the same treatment; a score past the float range is that scorer's error,
  never a raise (review #7, findings 4 and 5).
- `compare_experiments` pages by example id with a bounded scan per call and does not read
  input, expected or output when content is off (review #7, findings 6 and 8).
- Without `mcp_include_content`, `compare_experiments` omits stored error text and scorer
  details, and `get_trace` omits span error text, since a redactor such as `HashContent`
  leaves error text in clear (review #7, finding 7).

- OpenTelemetry ingest moves every attribute that carries prompt, completion, message,
  tool or document text (OpenInference and GenAI conventions) out of `attributes` into
  `input` or `output`, so every redactor sees it; `HashContent` alone no longer leaves
  such text in clear (review #6 finding 6). A JSON scalar string stays a string.
- The store's reads never send Postgres text it would refuse: a trace id, `:model`,
  `:name` or `:scope` filter with a NUL byte or invalid UTF-8 is not found or matches
  nothing instead of reporting the database unavailable, and such `:scopes` entries are
  dropped (review #6 finding 5).
- The trace list's row links and its newest-trace link percent-encode the trace id the
  same way the detail page does, so an id holding `/`, `?` or `#` opens its own trace
  (review #6, finding 8).
- The AC-1.12.8 browser check seeds a trace taller than a phone screen and asserts the
  panel's top moves into the viewport, so it fails when the scroll-to dispatch or its
  listener is removed (review #6, finding 9).
- An MCP tool argument sent as JSON `null` counts as absent, so its default applies and a
  required one is reported missing; a fault inside a tool handler or while encoding its
  result is a generic `isError` result plus `[:cupel, :internal_error]`, never an HTTP 500
  (review #6, finding 10).
- `query_sql`'s statement check treats `E'...'` as an escape string only when the `E`
  stands alone, so `date'...'` and `x.e'...'` are read as plain literals (review #6,
  finding 11).
- A normal shutdown and `Cupel.Writer.flush/2` during a retry backoff send the buffer at
  once instead of dropping it, and `stats/1` reports no backoff once it is cancelled
  (review #6, finding 1).
- `Cupel.Writer.flush/2` past its deadline returns `{:error, :timeout}` and leaves a healthy
  insert in flight to finish, and `flush(server, :infinity)` works; each insert is still
  bounded by `writer_insert_timeout_ms` (review #6, finding 4).
- A `:scope` given as an integer or an atom is stored as its string; any other non-string
  value records nothing and emits `[:cupel, :internal_error]` instead of falling back to the
  parent's scope (review #6, finding 2); every span and LLM call opened inside it is dropped
  too, so none falls back to the enclosing scope. `Cupel.Context` gains `dropped`.
- `mix dev` seeds its 120 demo traces on an empty database again: it counts before inserting
  the two fixed traces.
- The `:name` option refuses `nil`, `true` and `false`, and a span's `:instance` of `true`
  or `false` is ignored like `nil` (review #6, finding 3).
- A truncated struct, tuple or other value that is not plain JSON is stored as a marker
  without a `"head"`, so content a redactor left unchanged never reaches storage; a plain
  JSON value's head is the start of its JSON (review #6, finding 7).
- An experiment's Running and Stopped status no longer depends on the database session's
  `TimeZone`: `Cupel.Evals.summary/2`, `list_experiments/1` and `get_experiment/2` compare
  the timestamptz columns with `now()` directly (gap analysis, G18).
- Resuming a finished experiment that still has examples without a result clears its
  `finished_at` when the run starts, so the screen reads Running until the run sets it
  again at the end (gap analysis, G19).
- `mix cupel.eval` exits 1 with the message when the eval's `scorers/0` raises (a bad
  `Cupel.Scorers.Judge` option) instead of crashing with a stacktrace (gap analysis, G20).
- Migration version 1 adds the index `(kind, started_at)` on `cupel_spans` for the usage
  read, and version 2 adds `(example_id)` on `cupel_results` for the cascade from a deleted
  example (gap analysis, G21).
- `mix cupel.eval --instance NAME` runs the eval against the Cupel instance started with
  that `name:`; without it the instance named `Cupel` runs it (gap analysis, G22).
- An eval run sets the experiment's `finished_at` only when every example of the dataset
  has a result, so a run that ends while an overlapping run is still filling results
  leaves the experiment unfinished, and the last run to end sets it (gap analysis, G19).
- The dashboard's access decision expires: the session records when the resolver decided,
  and a reconnect, live navigation or patch with a session older than the new
  `cupel_dashboard` option `:session_max_age` (seconds, default 3600) reloads the same page
  in full, so the resolver runs again and a revoked viewer loses access within that time.
  The new `:now` option (`{module, function, args}`) is the clock it is measured with
  (gap analysis, G27).
- The trace page shows the writer's headless truncation marker (a struct or tuple) as
  "Cupel stored only the size of this value: <n> KB." instead of the marker's raw JSON
  (gap analysis, G28).
- A cost that rounds up to a dollar reads "$1.00", not "$1.0000": the decimal places are
  chosen by the rounded value (gap analysis, G29).
- `Cupel.Migration`, the built-in scorers (`Cupel.Scorers.ExactMatch`, `.Contains`,
  `.JsonMatch`, `.Judge`) and the structs hosts receive (`Cupel.Dataset`, `Cupel.Example`,
  `Cupel.Experiment`, `Cupel.Result`) are documented public modules (gap analysis, G31).
- The stories now say what the code does for a page past the end: LiveView 1.2 applies a
  `push_patch` made inside `mount`, so a first load lands on the last page with no redirect
  (gap analysis, G32).
- An expired dashboard session refuses events: Add to dataset, delete example and every
  other event from a page left open past `:session_max_age` is halted before its handler
  runs, so nothing is written, and the page reloads in full (gap analysis, G27).
- An expired dashboard session stops live refresh: a message to the view, such as the
  experiment page's 2 s `:refresh` tick, reloads the page in full instead of reading new
  results (gap analysis, G27).
- `Cupel.Redactor.HashContent` also hashes a span's `error` and every string in its
  `attributes` (the `"exception.stacktrace"` Cupel records, `annotate/1` and
  `record_llm_call/1` extra keys), except a documented allowlist of call-identifying keys
  (model, provider, token counts, cost, finish reason, request and response ids, HTTP
  status, error type). `DropKeys` documents that it never touches `error` (gap analysis G1).
- Redaction runs in the process that records a span, before it is sent to the writer, so
  the writer never holds unredacted content; a span whose redactor fails is dropped there
  (`:redactor_error`), and a span for an instance with no configuration is not sent
  (`:not_running`). The writer's status and crash reports show counts, never spans.
  `[:cupel, :internal_error]` and `[:cupel, :resolver, :error]` carry the reason's shape
  (`Cupel.InternalError.describe/1`, such as `"RuntimeError"` or `"{:badarg, string}"`),
  never an inspected host value, and so does the OpenTelemetry exporter's report
  (gap analysis G2).
- `Cupel.Datasets.add_example/3` runs the instance's redactors and the `max_field_bytes`
  bound over `input`, `expected` and `metadata` before the insert (`{:error,
  :redactor_error}` when a redactor fails), and every eval result does the same for its
  output, error and each scorer's details and error (a result whose redactor fails is
  stored as an error with no content). A span's `error` text is now bounded by
  `max_field_bytes` too (gap analysis G3).
- `Cupel.Datasets` and the README document that datasets, examples and experiment results
  are kept until the host deletes them; the pruner deletes only spans (gap analysis G4).
- New option `:now` (a 0-arity clock, default `&DateTime.utc_now/0`): `trace/3`, `span/3`,
  `record_llm_call/1` and stored eval results stamp their times with it (gap analysis G5).
- Each failed writer insert attempt emits `[:cupel, :writer, :insert_error]` with the
  batch `count`, `duration`, and metadata `name`, `writer`, `reason` (a kind, never the
  error text), `attempt` and `backoff_ms` (gap analysis G6).
- The MCP endpoint validates `Origin`, as MCP 2025-06-18 requires: a request whose `Origin`
  is not listed in `allowed_origins:` and is not the request's own loopback host and port
  (`localhost`, `127.0.0.0/8`, `::1`), or is `null` or malformed, gets HTTP 403 with
  JSON-RPC error -32001 before the resolver is asked; a request without `Origin` passes.
  A non-loopback `Host` is never trusted on its own, because under DNS rebinding it names
  the attacker's site. An IP host is compared in its canonical form, so `http://[::1]:4000`
  matches a request to `::1` or `[::1]` on port 4000.
  `cupel_mcp` takes `allowed_origins:` to trust more browser origins (gap analysis, G7).
- `query_sql` reads only Cupel's `cupel_*` tables in the instance's prefix: a statement
  whose plan scans the host's own tables, `pg_catalog` or `information_schema` is refused,
  as are functions outside `pg_catalog` and, before any query, built-ins that read files,
  large objects, other sessions or other databases, run SQL from a string or act on the
  server (`pg_read_file`, `pg_ls_dir`, `lo_*`, `dblink*`, `query_to_xml`, `ts_stat`,
  `pg_stat_get_backend_*`, `pg_terminate_backend` and the rest listed in the `sql` guide); `search_path` is the
  prefix alone, without `public` (gap analysis, G8).
- `query_sql` reads the statement as PostgreSQL does: a dollar-quote tag may hold bytes
  0x80-0xFF (`$é$`), a `--` comment ends at `\r` as well as `\n`, and the statement runs
  with `standard_conforming_strings` on. `SELECT $é$ ' $é$, query_to_xml(...)` had hidden
  its call from the text checks and returned `pg_catalog` rows. The deny list and the
  pg_catalog-only check also run a second time over the calls in the EXPLAIN (VERBOSE)
  plan, which catches a call the text does not show, such as one inside a `cupel_*`
  view (security review of #8).
- `Cupel.Store.usage/1` joins each LLM span to its trace root only when grouping by scope
  or filtering by a scopes list (gap analysis, G9).
- `DBConnection.EncodeError`, `Ecto.Query.CastError` and `DBConnection.OwnershipError` from
  a `Cupel.Store`, `Cupel.Datasets` or `Cupel.Evals` call are `{:error, :unavailable}`, never
  raised (gap analysis, G10).
- The MCP trace tools read through the instance's `:dashboard_store`, as the dashboard does,
  and an MCP request's clock is the instance's new `:now` option (default
  `&DateTime.utc_now/0`) (gap analysis, G11).
- The OpenTelemetry exporter's default sink bounds the writer by the instance's
  `max_writer_bytes` as well as its `writer_buffer_size` (gap analysis, G12).
- An MCP notification asks the resolver first: a refused viewer gets the refusal, not 202
  (gap analysis, G13).
- `add_span_to_dataset` with a dataset of another scope than the span answers "That dataset
  is in another scope than this span, so the span cannot be added to it." instead of the
  dashboard's "reload the trace" text (gap analysis, G14).
- Adding a span to a new dataset by name, on the dashboard or over MCP, creates the dataset
  and copies the span in one transaction, so a span or root pruned meanwhile leaves no
  empty dataset (gap analysis, G16).
- `plug` is declared as a dependency (`~> 1.15`); `phoenix` already brought it, so nothing
  new is fetched (gap analysis, G17).
- `Cupel.Redactor.Mask` fails closed when a pattern hits PCRE's match or recursion limit:
  it raises `Cupel.Redactor.Mask.MatchLimitError`, so the span is dropped as
  `:redactor_error` instead of stored unmasked (hardening, #11 item 1).
- A failed span's stack trace shows each frame's arity instead of its arguments, and its
  error text shows the shape of the term a `MatchError`, `CaseClauseError`, `KeyError`,
  throw or exit carried (atoms kept, other values as `<binary>`, `<integer>`, ...), with an
  exception's own message cut to 1 KB, so a DropKeys-only setup no longer stores the
  values the failed call handled (hardening, #11 item 2).
- `Cupel.Redactor.DropKeys` also removes keys inside strings that hold a JSON object or
  array (OpenAI tool-call `arguments`, exporter attributes such as
  `llm.invocation_parameters`), at any depth; such a string is re-encoded only when an
  entry was dropped (hardening, #11 item 3).
- `Cupel.Redactor.HashContent` hashes the string keys of every map that is not a message
  (a tool result shaped `%{"Jane Doe" => ...}`), hashes a role outside the known set and a
  part type that is not a short lowercase name, and takes `hash_numbers: true` and
  `hash_dates: true` to hash numbers and dates; its moduledoc no longer claims more than
  it does (hardening, #11 item 4).
- The unpriced-model warning quotes the model (`No price for model "X": cost is blank.`),
  so a model string carrying a newline or an escape code cannot forge a log line, and a
  writer warns about and remembers at most 1,000 unpriced models (hardening, #11 item 7).
- README, `docs/DESIGN.md` and `Cupel.Redactor` say that redactors run in the recording
  process with no time limit, beside the promise that a request never waits on the
  database (hardening, #11 item 46).
- An eval result's error and a scorer's error store the shape of the term a task or
  scorer failed on (a `MatchError`, a non-string `{:error, reason}`, a throw, an exit, a
  non-JSON output), never its values; a string reason or an exception's own message is
  kept, cut to 1 KB. The judge's raised-error text is built the same way
  (hardening, #11 item 2).
- The error text of a failed span, eval result, scorer or judge call fails closed: an
  exception's text is built from its fields (term fields shaped), never from its message,
  whether Elixir or a dependency defines it, so `Enum.OutOfBoundsError`, the
  `ArgumentError` Elixir builds from an Erlang `{:badarg, term}`, `File.Error`'s path,
  `Ecto.InvalidChangesetError`'s changeset, `Ecto.Query.CastError`'s value and
  `Postgrex.Error`'s `Key (ssn)=(...)` detail no longer store the value. A message is kept
  only when the top stack frame's module belongs to the host app, the application of the
  instance's repo, and then only an exception the host app defines keeps `message/1`, an
  Elixir one keeps its `:message` field, and a dependency's exception the host code raised
  or re-raised (`raise e`) keeps nothing; otherwise it reads `(message withheld, raised in M.f/a)` with the other
  fields' shape. With no instance (`Cupel.Evals.score_example/3`, a judge called directly,
  a span with only a `:sink`) no message is kept (hardening, #12 review 1).
- `Cupel.Redactor.DropKeys` replaces a string that starts like a JSON object or array, spells
  a configured key in quotes (`"ssn"`, `\"ssn\"`, `'ssn'`, or through a `\u` escape) and
  does not decode (tool-call arguments cut off at `max_tokens`, a trailing comma) with
  `"[DropKeys: undecodable JSON removed]"` instead of storing it as it was; prose that only
  starts with a bracket keeps its text (hardening, #12 review 2).
- The pruner works through a backlog at most 10 batches (50,000 rows) per run and, when rows
  may be left, runs again 5 s later instead of after `prune_interval`; `Cupel.Pruner.prune/2`
  takes `:max_batches` and returns `more: true` when it stopped there (hardening, #11 item 34)
- The pruner deletes through `Cupel.Store.guard/1`: a process with no sandbox connection, a
  repo that is not started or a database failure is `{:error, :unavailable | :timeout}` in
  the `[:cupel, :pruner, :run]` event, never a crash (hardening, #11 item 35)
- The pruner reads the instance's `:now` clock (hardening, #11 item 36)
- The pruner's deletes pass `log: false` and `telemetry_options: [cupel: true]`, so they are
  not logged as host queries (hardening, #11 item 6)
- `Cupel.Migration` and the `:prefix` option accept only a plain schema name matching
  `^[A-Za-z_][A-Za-z0-9_]{0,62}$`, refused with `ArgumentError` before any SQL runs
  (hardening, #11 item 37)
- `Cupel.Migration.migrated_version/2` is renamed `migrated_version!/2`, since it raises when
  its query fails (hardening, #11 item 38)
- README and DESIGN.md state the PostgreSQL 12 floor (the pruner's `MATERIALIZED` CTE)
  (hardening, #11 item 40)
- Cupel installs on Elixir 1.17 / OTP 26 and later, with `ecto_sql ~> 3.12`,
  `postgrex ~> 0.19`, `plug ~> 1.15`, `jason ~> 1.4`, `decimal ~> 2.0 or ~> 3.0` and
  `telemetry ~> 1.0`, each the lowest version the suite passes at (hardening, #11 item 41)
- CI runs the suite on Elixir 1.20 / OTP 28 with Postgres 16 and on Elixir 1.17 / OTP 26
  with Postgres 12, the latter once more with every runtime dependency at its floor
  (`CUPEL_LOWEST_DEPS=1`) (hardening, #11 item 42)
- The lowest-deps job also pins `phoenix_live_view` at 1.2.17 and the optional
  `opentelemetry_api` 1.5.0 and `opentelemetry` 1.7.0, so every floor `mix.exs` states is a
  tested one (hardening, #12 review 16)
- Every GitHub Action in CI is pinned to a full commit SHA, its release tag in a comment
  (hardening, #11 item 43)
- The README installs `{:cupel, "~> 0.1"}` from Hex and states the release status
  (hardening, #11 item 44)
- `SECURITY.md`: report a vulnerability privately through the repository's Security tab;
  0.1.x is supported (hardening, #11 item 45)
- A span the database would never accept no longer stalls the writer: `Span.to_row/1`
  refuses an improper list, JSON nested more than 64 deep, a Decimal of more than 1,000
  digits, a `started_at` outside years 1 to 9999 or in another calendar, an id over 128
  bytes, a scope over 1 KB and a name, model or provider over 2 KB, and rounds `cost` to
  its column's 10 places; a chunk Postgres still refuses with a data error (SQLSTATE class
  22, 23 or 54) or that cannot be encoded is split until the refused rows stand alone, the
  refused rows counted `invalid` (hardening, #11 item 8).
- The caller of `Cupel.Writer.enqueue/2` bounds each field (`max_field_bytes`), sized with
  `:erlang.external_size/1` instead of `inspect/2`, so the one writer no longer spends its
  time on it; the overload gate counts the bytes sent to the writer and not yet taken in on
  a `:counters` ref held by the instance's configuration, so large prompts held off-heap
  count, where `Process.info(:memory)` saw none of them (hardening, #11 item 9).
- A span is bounded before its size is checked, so a call with a large base64 image is
  stored with its fields truncated instead of being dropped whole; `max_span_bytes`
  (default 1 MiB) is a configuration option, and a span larger than `max_writer_bytes` is
  dropped as `:too_large` (hardening, #11 item 11).
- `name`, `model` and `provider` are cut to 1 KB like `error` (a tool span's name is chosen
  by the model); `scope` is not cut, so two long scopes never merge into one tenant, and
  `Span.to_row/1` refuses one over 1 KB (hardening, #11 item 5).
- `max_writer_bytes` defaults to 32 MiB instead of 256 MiB; an instance holds at most about
  twice that (buffer with the batch in flight, and mailbox), sized in DESIGN.md's failure design (hardening, #11
  item 12).
- `Cupel.Config` refuses an Ecto repo whose adapter is not `Ecto.Adapters.Postgres`
  (hardening, #11 item 15).
- `Cupel.Store` passes `log: false` and `telemetry_options: [cupel: true]` on every repo
  call, so span content is no longer logged as query parameters and a host's Ecto
  telemetry handlers can tell Cupel's queries from their own (hardening, #11 item 6).
- The OpenTelemetry exporter stores by default only LLM spans (a record with
  `openinference.span.kind` or any `gen_ai.*` attribute) and their ancestors in the same
  export batch, instead of every HTTP and SQL span the host emits; `keep_all: true` stores
  every record except queries on Cupel's own tables. A stored span whose parent is not in
  its batch is stored as a root with the parent's id in `attributes["cupel.parent_span_id"]`,
  so its trace is listed even when the host's request span ends in a later batch. The
  moduledoc runs the exporter as an additional span processor beside the host's own
  (hardening, #11 item 10).
- The exporter's moduledoc says that a client's `traceparent` chooses the trace id and that
  a public endpoint should not extract it from untrusted requests (hardening, #11 item 13).
- `Cupel.flush(instance \\ Cupel, timeout \\ 5_000)` writes the buffered spans now, for a
  script, release task or short-lived machine about to exit (hardening, #11 item 14).
- The trace detail panel shows a value nested deeper than 32 levels as compact JSON instead
  of pretty JSON, whose size grows with the square of the depth, so a deep value can no
  longer stall the viewer's node before the 100 KB cut (hardening, #11 item 17)
- The trace detail screen builds its tree from summary columns (`Cupel.Store.get_trace/2`
  with `content: false`) and reads only the selected span's content (`get_span/3`), so a
  viewer's LiveView no longer holds the input, output and error of up to 2,000 spans; a
  span pruned since the page loaded says its content is gone (hardening, #11 item 18)
- `allow_dev: true` lets in only a request whose `Host` header and peer address are both
  loopback, on the dashboard and the MCP endpoint alike, so a dev server bound to `0.0.0.0`
  or a staging box built in `:dev` no longer shows every scope and `query_sql` to anyone who
  reaches it; a proxied dev setup needs a resolver (hardening, #11 item 19)
- `Cupel.Migration` version 3 adds partial indexes on root spans (`started_at, id` and
  `scope, started_at, id`, `WHERE parent_span_id IS NULL`), and the trace list loads its
  page first, then counts with `Cupel.Store.count_traces_capped/1`, which stops past 10,000
  traces ("of more than 10,000"); a failed count leaves the rows on screen with the error
  flash (hardening, #11 item 20)
- Version 3 builds its indexes `CONCURRENTLY`, so a large `cupel_spans` keeps taking the
  writer's inserts; the migration that applies it sets `@disable_ddl_transaction true` and
  `@disable_migration_lock true`. Without them it builds on an empty table and raises
  naming the attributes when the table holds rows; an index a failed concurrent build left
  invalid is rebuilt (hardening, #11 item 39)
- A dashboard session whose access decision was made more than 300 s in this node's future
  is no longer fresh, so a node with a fast clock cannot mint a session that outlives the
  max age by its skew (hardening, #11 item 24)
- A dataset name is at most 200 characters, its description at most 2,000 and its scope at
  most 1,024 bytes, refused in the changeset before any query; a name that overflowed the
  unique index used to read as "unavailable". The dashboard's name field and the MCP
  `dataset_name` argument state the limit (hardening, #11 item 23)
- A dataset name is also at most 800 bytes, so 200 characters heavy with combining marks
  are refused with the validation message instead of failing the unique index as
  "unavailable"; the dashboard and MCP messages state both limits (hardening, #12 review 6).
- `cupel_dashboard`'s `:resolver` and `:dashboard_repo` must be module names: `true`,
  `false` or a plain atom such as `:repo` now fails the router's compile instead of failing
  on the first mount (hardening, #12 review 7).
- `phoenix_live_view` is required as `~> 1.2.17`, the minor release of the LiveView client
  the dashboard bundles (1.2.18); 1.3 is unreleased, so its compatibility is unknown
  (hardening, #11 item 25). Releases before 1.2.17 let a crafted join skip the `on_mount`
  hook that checks a dashboard viewer's access (CVE-2026-126334, CVE-2026-147458). The
  README states the requirement and what the upgrade from LiveView 1.1 touches (#13).
- `mix.lock` moves to `db_connection` 2.10.3 (CVE-2026-133555, #16), `phoenix` 1.8.19,
  `plug` 1.21.0, `hpax` 1.1.1, `decimal` 3.2.1 and `postgrex` 0.23.1, which clears every
  advisory `mix hex.audit` reported. A query whose timeout passes while it waits for a
  connection, a new error in `db_connection` 2.10.3, reads as `:timeout`, not
  `:unavailable`.
- `Cupel.Resolver` gains the optional `can_edit?/1`. A viewer it answers `false` for reads
  datasets but sees no Delete or Add to dataset, a forged event writes nothing, and the MCP
  tool `add_span_to_dataset` refuses; a resolver without it lets every viewer edit, as
  before. A failing `can_edit?/1` keeps read access and denies edit (hardening, #11 item 22)
- Dashboard pages read the database once per page view, in the connected mount; the HTTP
  render no longer runs the same queries first. `cupel_dashboard` takes `dashboard_repo:`,
  an Ecto repo (a read replica) for every dashboard read; deleting an example and adding a
  span to a dataset still write through the instance's repo (hardening, #11 item 21)
- MCP `get_trace` lists spans without their input, output or attributes (each error cut to
  1,000 characters) and reads one span's content on its own, so a span past the
  2,000-span list cap is found; `search_traces` counts at most 10,000 traces and adds
  `total_capped` (hardening, #11 items 18, 20)
- `query_sql` calls only the functions on an allow list (aggregates, window, math, string,
  JSON, date/time, array, cast and comparison functions, `current_setting`) instead of
  refusing a deny list, so `pg_advisory_lock`, `pg_create_physical_replication_slot`,
  `pg_stat_reset`, `pg_hba_file_rules` and every other built-in off the list are refused by
  name, including the attribute form `(42::bigint).pg_advisory_lock`; the plan check uses
  the same list (hardening, #11 item 26, item 27).
- `query_sql` refuses an operator defined in Cupel's schema, and a type whose input, cast
  or domain check runs a function outside `pg_catalog`, before the statement is planned:
  PostgreSQL ran such code while planning, and an inlined one left no trace in the plan
  (hardening, #11 item 30).
- `query_sql` cuts each row to 8,192 characters of its JSON text inside PostgreSQL, so a
  huge value no longer reaches the BEAM before the 4,000-character cut; a cut row comes
  back as that text with "…" and the result counts it in `rows_cut`. Values are now
  PostgreSQL's JSON forms: an interval, uuid or bytea as Postgres text instead of Elixir
  `inspect` output (hardening, #11 item 28).
- `query_sql` refuses, naming the setting, while `mcp_include_content` is false: its rows are
  span content, which the other tools leave out without it. Every MCP tool error's text is
  cut to `mcp_max_result_bytes`, as results already were (hardening, #11 item 29).
- `Cupel.Scorers.Judge` takes the judge's last verdict, so a judge that quotes an output's
  own `{"score": 1}` ahead of its verdict is no longer scored by the quote; each `{{input}}`,
  `{{expected}}` and `{{output}}` now sits between `<input>`, `<expected>`, `<output>`
  tags it cannot close, under a line saying the text inside is data (hardening, #11 item 31).
- `Cupel.Scorers.Judge` reads the verdict from the end of the answer: the prompt asks the
  judge to end with the JSON object and write nothing after it, and the verdict is the
  object that ends the answer (only whitespace and a closing fence may follow), so quoted
  fences, an odd number of them or an unclosed quote before it cannot steer the parser. An
  answer with text after its last object is `:unparseable_judgement` (hardening, #12 review 10).
- `mix cupel.eval` takes `--fail-on-error` (exit 2 when an example of the experiment errored
  or timed out) and `--min-score SCORER=X`, repeatable (exit 2 when that scorer's mean is
  below X); a `--min-score` naming no scorer of the eval exits 1 before running. Without
  them the task still exits 0 when examples fail (hardening, #11 item 32).
- `mix cupel.eval --fail-on-error` and `--min-score` exit 2 when the experiment is still
  unfinished after the run (another run of it held some examples, or examples were added
  during the run), naming how many examples have no result, or saying another run is still
  finishing when every example already has one; a run without either flag
  still exits 0 (hardening, #12 review 11).
- Two runs of one experiment at once split the pending examples instead of both running
  each one: a run claims an example with a Postgres advisory lock (on one extra connection
  it opens with the repo's settings) before running it, and the claims end with the run
  (hardening, #11 item 33).
- `query_sql` no longer allows `repeat`, `lpad`, `rpad` or `array_fill`, and refuses a
  statement whose plan is over 262,144 bytes inside PostgreSQL, so a constant the planner
  folds never reaches the app's node whole (hardening, #11 item 28).
- A batch holding a row Postgres refuses can no longer stall the writer on a slow
  database: the refused chunk is split in halves down to the refused rows (one bad row
  among n costs about 2 log2(n) round trips instead of n; when both halves of a split are
  refused too, they go row by row, so a refusal in every row costs about n + 3, not 2n),
  and an insert that times out is
  retried with half as many spans, the size doubling back after each success
  (hardening, #12 review 3).
- The writer's byte gate adds a span's bytes and then checks the sum, giving them back on
  overflow, so callers enqueueing at once can no longer pass `max_writer_bytes` together
  (hardening, #12 review 4).
- The OpenTelemetry exporter stores a span as a root when its parent is in the same batch
  but cannot be mapped, so the trace is still listed; the moduledoc says that a parent the
  writer drops later still leaves its children off the list (hardening, #12 review 5).
- The batch the writer is inserting counts against `max_writer_bytes` with its buffer, so
  an instance holds at most about twice `max_writer_bytes` during an outage, as documented,
  instead of three times (hardening, #12 review 13).
- `query_sql`'s lexer turns each quoted identifier into a token naming it, so a `(`, `.`
  or `AS` inside a quoted name (`"a as "`, `"a."`) no longer hides the calls written
  between two quoted identifiers from the allow-list, attribute-notation and pg_catalog
  checks; a quoted identifier with no closing quote, a `"` in a relation's alias and a NUL
  byte are refused (hardening, #12 review 8, 9).
- An error PostgreSQL raises while planning a `query_sql` statement comes back as its
  SQLSTATE alone, unless it is a syntax or name error (class 42) or an unsupported feature
  (0A): planning evaluates expressions before the checks finish, and a cast error had
  carried a host table's contents to the agent (hardening, #12 review 8, 9).
