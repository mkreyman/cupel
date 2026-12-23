# Cupel design

Cupel gives an Elixir/Phoenix application what Arize Phoenix and Langfuse give a
Python one: a record of every LLM call, tool call and agent step, a screen to read
them on, and an eval runner that turns real traces into datasets and scores new
versions of a prompt or a model against them. Unlike those tools it is a library,
not a service. It writes to the host application's own Postgres, and its dashboard
is a LiveView mounted in the host's router, the way LiveDashboard and Oban Web are.

## Why it exists (prior art, 2026-11-12)

The capture side is already solved on Hex, and Cupel does not redo it:

| package | what it does | latest | recent downloads |
|---|---|---|---|
| `req_llm` | `:telemetry` on every request, an OpenTelemetry bridge producing GenAI client spans | 1.30.0, 2026-11-03 | 500k |
| `langchain` | `LangChain.OpenTelemetry`, a subset of the GenAI semantic conventions | 0.15.8, 2026-11-02 | 231k |
| `agent_obs` | agent loop, tool and LLM spans with OpenInference attributes; a handler for Arize Phoenix | 0.1.7, 2026-09-03 | 8k |
| `langfuse` | unofficial Langfuse SDK | 0.2.0, 2026-03-31 | 2k |

Every one of them exports to a service outside the application. Nothing on Hex
stores traces in the application's database, shows them in a LiveView, or runs
evals over them. That is the gap. KB finding `be0bcb35` records the scan.

## What it is made of

1. **Ingest.** Three ways in, all producing the same span record:
   - `Cupel.trace/3` and `Cupel.span/3` wrap a function, as `:telemetry.span/3`
     does, for an application that calls an LLM through its own client.
   - `Cupel.record_llm_call/1` records a finished call after the fact.
   - `Cupel.OpenTelemetry.Exporter`, an OpenTelemetry span exporter, reads spans
     that ReqLLM, LangChain, agent_obs or any OpenTelemetry instrumentation already
     produce, and maps the GenAI semantic conventions and OpenInference attributes onto
     the span record. It runs as an additional span processor beside the host's own
     exporter, stores by default only LLM spans (and the request spans above them in the
     same batch; a stored span whose parent is not stored in its own batch becomes a
     root, so an LLM parent that ends in a later batch gives its trace more than one
     root), never Cupel's own queries, and compiles only when the host has
     `:opentelemetry`.
2. **Redaction.** A `Cupel.Redactor` behaviour runs on every span before it is
   written. Built-ins drop keys, mask by regex, and replace message content with a
   hash. A host that handles PHI configures it; with none configured Cupel stores
   what it is given and logs once at boot that no redactor is set.
3. **Writer.** One buffered writer process per node batches spans into the database.
   The calling process runs the redactors and sends a message; it never waits on the
   database. The redactors have no time limit (see Failure design).
4. **Store.** Ecto schemas in the host's Postgres, created by a versioned migration
   the host generates (`Cupel.Migration`, as Oban does). Every list is paginated; the
   trace list reads its page first and counts at most 10,001 roots, over partial
   indexes on root spans that version 3 builds `CONCURRENTLY`.
   PostgreSQL 12 is the floor: the pruner's delete uses a `MATERIALIZED` CTE, which 12
   introduced. CI runs the suite on 12 and 16.
5. **Cost.** Token counts multiplied by a price table the host configures. Cupel
   ships no prices, because a bundled list goes stale.
6. **Retention.** A pruner process deletes spans older than the configured age in
   bounded batches.
7. **Dashboard.** `cupel_dashboard "/cupel"` in the host router mounts a trace
   list and a trace detail screen (span tree, messages, tool calls with arguments and
   results, tokens, cost, latency, errors). Access goes through a resolver the host
   supplies. It ships its own small CSS and JS, so it does not depend on the host's
   Tailwind or bundler.
8. **Evals** (release 2). Datasets of examples, many of them copied from real traces;
   an experiment runs a task function over a dataset and scores each output with
   scorers; a screen compares two experiments side by side. An LLM-judge scorer calls
   a function the host supplies, so Cupel needs no HTTP client.
9. **MCP.** `cupel_mcp "/cupel/mcp"` in the host router serves the same data to a coding
   agent (Claude Code, Codex) over MCP: search traces, read one trace, total tokens and
   cost by model, and in release 2 build datasets from spans and compare experiments.
   It uses the dashboard's resolver and scopes, keeps no session, returns size-capped
   summaries, and leaves message content out unless the host turns it on. Read-only SQL
   exists only on a dev mount (`allow_dev` in `:dev`), where every viewer sees every
   scope anyway, because on any other mount raw SQL would bypass the scope filter.
   Agent guides load on demand (`load_guide`), and `mix cupel.gen.skill` writes them
   as a Claude Code skill.

## Design principles

Cupel follows the Elixir library guidelines: it reads no application environment, takes
every setting as an option, and injects every collaborator through a behaviour with a default,
so a host's tests never touch global state to steer it. Its surface is declarative (a child
spec, a router macro, `use Cupel.Eval` with options), its core is pure functions over plain
maps, and processes exist only for batching, scheduling and concurrency. The epic README's
`## Design principles` is the binding list.

## Dependencies

Every runtime dependency is one the host application almost certainly already has,
and each is actively maintained. Download figures from the Hex API on 2026-11-12,
versions and release dates on 2026-12-23.

| dependency | kind | latest | released | recent downloads | why it stays |
|---|---|---|---|---|---|
| `ecto_sql` | required | 3.14.0 | 2026-05-19 | 5.8M | the store |
| `postgrex` | required | 0.23.1 | 2026-12-15 | 5.5M | the store; Postgres is the only supported database |
| `phoenix_live_view` | required | 1.2.18 | 2026-12-15 | 5.1M | the dashboard; brings `phoenix` (1.8.19, 2026-12-14) |
| `plug` | required | 1.21.0 | 2026-12-22 | 0.75M in 7 days | the MCP endpoint (`Cupel.MCP.Plug`) calls Plug directly; `phoenix` already depends on it, so declaring it fetches no new code |
| `jason` | required | 1.4.5 | 2026-05-05 | 11.1M | JSON encoding of span attributes; Phoenix already needs it |
| `decimal` | required | 3.2.1 | 2026-12-11 | 7.9M | cost arithmetic; Ecto already depends on it, and Cupel calls it directly |
| `telemetry` | required | 1.4.3 | 2026-11-16 | 9.3M | Cupel's own events |
| `opentelemetry_api` | optional | 1.5.0 | 2025-10-17 | 3.0M | the exporter only |
| `opentelemetry` | optional | 1.7.0 | 2025-10-17 | 2.8M | the exporter's behaviour; the repo released `opentelemetry_exporter` 1.11.0 on 2026-09-16, so the project is active and the API is stable by design |

The requirements in `mix.exs` state the lowest version each runtime dependency is tested
at, not the latest: `ecto_sql ~> 3.12` (the first whose Ecto leaves the query prefix off a
CTE name, which the pruner needs), `postgrex ~> 0.19`, `phoenix_live_view ~> 1.2.17`
(the first release where a crafted join cannot skip `Cupel.Web.Auth`, a `live_session`
`on_mount` hook),
`plug ~> 1.15`, `jason ~> 1.4`, `decimal ~> 2.0 or ~> 3.0` and `telemetry ~> 1.0`, and the
optional `opentelemetry_api ~> 1.5` and `opentelemetry ~> 1.7`, on Elixir 1.17 and OTP 26
or later. CI's lowest-deps job resolves each at exactly its floor. Several of those floor versions
have published advisories fixed in later releases (`mix hex.audit` names them); none is in
code Cupel calls on untrusted input, and a host's own lock decides what it runs.

Considered and dropped, because Cupel can do the job in a few dozen lines of its own:

| package | what it would have done | what Cupel does instead |
|---|---|---|
| `nimble_options` | validate configuration | `Cupel.Config` validates its own small keyword list |
| `oban` | schedule the pruner and eval runs | a supervised pruner process (its delete is idempotent, so two nodes running it is harmless); an eval run starts its own `Task.Supervisor` and uses `Task.async_stream/3` |
| `req` | call a model for the LLM-judge scorer | the host passes a judge function, which already uses the host's own client |
| `protobuf`, an OTLP receiver | accept spans over the network | an in-process exporter; a service that wants OTLP over the network can run an OpenTelemetry Collector |
| `req_llm`, `langchain`, `agent_obs` | integrations | none needed: they produce OpenTelemetry spans, which the exporter reads |
| `tailwind`, `esbuild` at runtime | dashboard assets | assets are built when the package is released and shipped in `priv/static`; `esbuild` is a dev-only dependency |

Dev and test only: `ex_doc`, `credo`, `dialyxir`, `esbuild`, `bandit` (the `mix dev` endpoint), `lazy_html` (`Phoenix.LiveViewTest` parses HTML with it). None ship to the host.

A new runtime dependency needs the same check before it is added: released in the last
12 months (or stable by design, said so here), widely used, and not something
Cupel can write in under a day.

## The span record

One table holds every span; a trace is the set of spans sharing a `trace_id`, and its
root span is the one with no parent.

| field | meaning |
|---|---|
| `trace_id`, `span_id`, `parent_span_id` | OpenTelemetry ids (hex strings) |
| `scope` | an opaque string the host sets per span, usually a tenant id; the dashboard filters by it and the resolver may restrict a viewer to their scopes |
| `kind` | `llm`, `tool`, `agent`, `chain`, `retriever`, `embedding`, `other` (OpenInference span kinds) |
| `name` | what the host or instrumentation called it |
| `model`, `provider` | for an `llm` span |
| `input`, `output` | JSON, after redaction: messages in, message out, or a tool's arguments and result |
| `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `cost` | counts (`input_tokens` leaves out the prompt-cache tokens, which have prices of their own), and cost from the price table (null when a count above 0 has no price) |
| `status`, `error` | `ok` or `error`, and the error text |
| `started_at`, `duration_us` | wall clock start, duration |
| `attributes` | every other attribute, JSON |

`(trace_id, span_id)` is unique, so a span that arrives twice is stored once.

## Failure design

- **Partition.** Cupel talks to one thing, the host's database. When it cannot be
  reached the writer keeps its buffer, retries with backoff, and past the buffer's
  bound drops the oldest spans and counts them (`[:cupel, :writer, :dropped]`).
  The host's request never waits on the database or the writer and never fails because
  of Cupel. It does run the redactors: they run in the calling process, before the span
  is sent, with no time limit, so a slow regex or a looping custom redactor delays that
  request by as long as it takes. `Cupel.Redactor.Mask` fails the span rather than
  backtrack without end (PCRE's match limit), but a custom redactor must bound its own
  work.
- **State.** Spans in flight live in the writer's memory and are lost if the node dies
  before a flush (at most one flush interval, default 1 s, or one batch). Everything
  written lives in Postgres. Configuration is the options of the host's child spec
  (`{Cupel, repo: ..., ...}`), validated by `Cupel.Config` when the instance starts and
  kept in `:persistent_term` under the instance's name; Cupel reads no application
  environment.
- **Retry.** Span inserts are `ON CONFLICT DO NOTHING` on `(trace_id, span_id)`. An eval
  result is unique on `(experiment_id, example_id)`, so re-running an interrupted
  experiment fills in only the missing examples. The pruner's delete is idempotent.
- **Memory.** The calling process redacts each span and bounds its fields
  (`max_field_bytes`, default 64 KiB; name, model and provider 1 KiB), then drops it when
  it is still over `max_span_bytes` (default 1 MiB). The writer's buffer holds at most
  `writer_buffer_size` spans, and the buffer and the batch being inserted together at most
  `max_writer_bytes` bytes (default 32 MiB); the spans sent to the writer but not yet taken
  in are bounded by the same byte count, all measured with
  `:erlang.external_size/1` so large prompts held off-heap count. An instance therefore
  holds about twice `max_writer_bytes` at worst during an outage: size it to a few percent
  of the node's memory (64 MiB on a 512 MB machine at the default).
- **Poison rows.** A span the database refuses (an index row too large, jsonb too deep, a
  value out of range) is refused by `Cupel.Span.to_row/1` before the insert; one that
  still reaches Postgres and fails with a data error has its chunk split in halves until
  the refused rows stand alone (about 2 log2(n) round trips for one bad row among n), and
  the refused rows are counted `invalid` in `[:cupel, :writer, :flush]`. No row is retried
  forever.
- **Slow.** The writer's insert has a timeout (default 15 s); a slow database fills the
  buffer, which is bounded. A batch that times out is retried with half as many spans,
  and the size doubles back after each success, so a batch one insert cannot finish in
  time never repeats unchanged. Dashboard queries are paginated and indexed on
  `(scope, started_at)` and `started_at`; the unique `(trace_id, span_id)` index serves
  lookups by trace, and `(kind, started_at)` the usage screen's LLM spans. The eval tables
  index every foreign key's lookup: `(dataset_id, id)` on examples, the unique
  `(dataset_id, name)` on experiments, the unique `(experiment_id, example_id)` and
  `(example_id)` on results (the cascade when an example is deleted). An eval task gets a per-example timeout
  (default 60 s) and a timed-out example is recorded as an error, not retried.
- **Reach.** The writer and pruner run under `Cupel`'s supervisor in each host
  node. The dashboard reads the database, so any node serves any trace. It reads once per
  page view, in the connected mount (the HTTP render reads nothing), through the mount's
  `dashboard_repo` when the host gives one (a read replica), so the dashboard can be kept
  off the primary pool; its two writes (delete an example, add a span to a dataset) go to
  the instance's repo. An experiment
  runs in the process that started it (a mix task or an IEx call); its results are in
  the database, so the screen shows progress from any node.

## Security

- The dashboard is reachable only through the host's router, inside the host's own
  authentication pipeline, and only when a resolver is configured. Without one, or when the resolver refuses
  the viewer, a request is redirected to `<mount>/forbidden`, which answers 403 (a LiveView
  cannot answer 403 on its first render). The one exception is a dev host that sets
  `allow_dev: true`, and only for a request whose Host header and peer address are both
  loopback, so a dev server bound to `0.0.0.0` or a staging box built in `:dev` stays closed
  to other machines and to DNS rebinding; a dev setup behind a proxy needs a resolver.
- The resolver decides who may view, and which scopes a viewer sees. Its optional
  `can_edit?/1` decides who may change datasets (delete an example, add a span, on the
  dashboard and over MCP); without it every viewer may.
- Redaction runs before storage, so redacted content never reaches the database.

## Releases

- **Release 1, traces:** ingest, redaction, writer, store, cost, retention, dashboard, MCP trace tools.
- **Release 2, evals:** datasets, experiments, scorers, eval screens, MCP eval tools.

HomeCareBilling is the first host. Moving HCB's three eval tools (`HomeCareBilling.Mcp.Eval`,
`mix hcb.paper_capture.eval`, `HomeCareBilling.AI.ReplayLLM`) onto Cupel is an HCB
epic, written after release 2, not part of this repository.

## Defaults the owner may change

- Name: Cupel (free on Hex on 2026-11-12). License: Apache-2.0.
- Repository private until the owner chooses to publish it and the Hex package.
- Writer: batch 100 spans or 1 s; buffer bound 10,000 spans and 32 MiB; one span at most
  1 MiB; insert timeout 15 s.
- Retention: 30 days; pruner every hour, 5,000 rows per delete.
- Dashboard page size 50.
- Eval concurrency 4; per-example timeout 60 s.
