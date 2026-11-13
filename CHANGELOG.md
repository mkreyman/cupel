# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `{Cupel, repo: MyApp.Repo}` child spec and `Cupel.Config`, which validates every option at
  start and names the bad one (US-1.1).
- `cupel_dashboard "/cupel", resolver: MyApp.CupelResolver` mounts the dashboard in the
  host router; the `Cupel.Resolver` behaviour decides who may view and which scopes they
  see, failing closed (`[:cupel, :resolver, :error]`) when it raises or answers outside its
  contract. Refused viewers get a 403 page. The dashboard ships its own prebuilt CSS and JS,
  and `mix dev` runs a demo host on port 4040 (US-1.10).
- `Cupel.Migration.up/1` and `down/1`: a versioned, idempotent migration the host calls from
  its own migration, creating `cupel_spans` and its indexes; the installed version is the
  table comment (`Cupel.Migration.migrated_version/2`). `Cupel.Span` and `Span.to_row/1`,
  the one check that turns a span map into a row (US-1.2).
- `Cupel.Redactor` behaviour, the `:redactors` option and the built-in redactors
  `Cupel.Redactor.DropKeys`, `Cupel.Redactor.Mask` and `Cupel.Redactor.HashContent`; a
  failing redactor fails the span instead of letting it through unredacted, and an instance
  started with no redactor logs one warning (US-1.4).
- `Cupel.Store`: idempotent chunked `insert_all/2`, paginated `list_traces/1` and
  `count_traces/1` with scope, time, model and status filters, and `get_trace/2`; a viewer's
  `:scopes` restrict every read, and database failures return `{:error, :timeout}` or
  `{:error, :unavailable}` instead of raising (US-1.3).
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
