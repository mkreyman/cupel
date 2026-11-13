# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `{Cupel, repo: MyApp.Repo}` child spec and `Cupel.Config`, which validates every option at
  start and names the bad one (US-1.1).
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
- `Cupel.Writer`: one buffered writer per instance that redacts each span once, inserts in
  batches (100 spans or 1 s), retries with jittered backoff (`Cupel.Backoff`), drops the
  oldest spans past its 10,000-span bound, and drains on shutdown; `Writer.enqueue/2` never
  waits and never raises. Options `writer_batch_size`, `writer_flush_interval_ms`,
  `writer_buffer_size`, `writer_insert_timeout_ms`, `writer_backoff_min_ms` and
  `writer_backoff_max_ms` (US-1.5).
