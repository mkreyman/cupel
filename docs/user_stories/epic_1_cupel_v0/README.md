# Epic 1: Cupel v0 (traces, then evals)

`docs/DESIGN.md` is the design; read it first. This file fixes the story order, the names
every story shares, what "done" means, and which test layer proves what. Stories are numbered in
the order they are built; never start a story before the ones in its `dependencies` are pushed
to the epic branch.

The repository is empty when this epic starts: every module named below is created by the story
the table names, and no story may cite an existing `file:line` for Cupel code. Citations to
external APIs name the package and version (e.g. `opentelemetry 1.7.0, :otel_exporter`).

## Stories, in build order

| # | story | depends on |
|---|---|---|
| 1.1 | Package skeleton: mix project, `Cupel.Config`, supervisor, test harness, CI | — |
| 1.2 | Versioned migration and the `Cupel.Span` schema | 1.1 |
| 1.3 | `Cupel.Store`: idempotent batch insert, paginated trace list and count, one trace with its spans | 1.2 |
| 1.4 | `Cupel.Redactor` behaviour and the built-in redactors | 1.1 |
| 1.5 | `Cupel.Writer`: buffered, bounded, batched writes that never block the caller | 1.3, 1.4 |
| 1.6 | Instrumentation API: `Cupel.trace/3`, `span/3`, `record_llm_call/1`, context across processes | 1.5 |
| 1.7 | `Cupel.OpenTelemetry.Exporter`: GenAI and OpenInference spans into the store | 1.5 |
| 1.8 | `Cupel.Cost`: price table and cost on each LLM span | 1.5 |
| 1.9 | `Cupel.Pruner`: retention in bounded batches | 1.2, 1.3 |
| 1.10 | Dashboard mount: `cupel_dashboard/2`, the resolver, shipped assets, the layout | 1.1 |
| 1.11 | Trace list screen | 1.3, 1.10 |
| 1.12 | Trace detail screen | 1.11 |
| 1.13 | Datasets and examples: migration v2, schemas, `Cupel.Datasets`, copy a span into a dataset | 1.3 |
| 1.14 | `Cupel.Evals`: experiments, the scorer behaviour, built-in scorers, `mix cupel.eval` | 1.13 |
| 1.15 | `Cupel.Scorers.Judge`: an LLM-judge scorer over a host-supplied function | 1.14 |
| 1.16 | Datasets screen and "Add to dataset" on the trace detail screen | 1.12, 1.13 |
| 1.17 | Experiments screen: list, results, two experiments side by side | 1.14, 1.10 |
| 1.18 | Crash isolation: a fault in Cupel stops recording, never the host (release 1) | 1.1, 1.5, 1.6, 1.8, 1.9 |
| 1.19 | MCP endpoint: `cupel_mcp/2`, trace and usage tools for coding agents (release 1) | 1.3, 1.10, 1.11 |
| 1.20 | MCP eval tools: datasets from spans, experiment summaries, compare (release 2) | 1.13, 1.14, 1.17, 1.19 |
| 1.21 | Dev-only MCP tools (read-only SQL, table description) and the agent guides and skill (release 1) | 1.10, 1.19 |

Each story's `dependencies` field is the authority; this table mirrors it. No story waits on an
event outside this epic.

**Releases.** Release 1 (traces) is 1.1-1.12, 1.18, 1.19 and 1.21 on `epic/cupel-r1`. Release 2 (evals) is
1.13-1.17 and 1.20 on `epic/cupel-r2`, cut from master after release 1 merges.

**Hub files**

| hub file | owner story | other stories that edit it |
|---|---|---|
| `mix.exs` | 1.1 | 1.7 (optional deps), 1.10 (dev-only `esbuild` and `bandit`, test-only `lazy_html`) |
| `lib/cupel/config.ex` | 1.1 | 1.4, 1.5, 1.8, 1.9, 1.10, 1.14, 1.18, 1.19, 1.21 (each adds its keys) |
| `lib/cupel.ex` (supervisor and public API) | 1.1 | 1.4 (the boot warning), 1.5, 1.6, 1.9, 1.18 (child_spec, the Guardian tree, the rescue boundary) |
| `lib/cupel/migration.ex` | 1.2 | 1.13 (version 2) |
| `lib/cupel/store.ex` | 1.3 | 1.11 (`trace_totals/2`, the `:name` filter), 1.19 (`usage/1`) |
| `lib/cupel/web/load.ex` | 1.11 | 1.12 (the `:timeout_message` option), 1.16, 1.17 (callers) |
| `lib/cupel/writer.ex` | 1.5 | 1.8 (the cost step), 1.18 (size checks, truncation after redaction) |
| `lib/cupel/backoff.ex` | 1.5 | 1.18 (the Guardian's restart delay) |
| `.github/workflows/ci.yml` | 1.1 | 1.7 (the no-optional-deps compile job), 1.10 (asset freshness, e2e setup) |
| `lib/cupel/router.ex` | 1.10 | 1.11, 1.12, 1.16, 1.17, 1.19 (`cupel_mcp/2`) |
| `lib/cupel/mcp/tools.ex` | 1.19 | 1.20 (the eval tools), 1.21 (dev tools, `load_guide`) |
| `lib/cupel/web/layout.ex` (navigation) | 1.10 | 1.16, 1.17 |
| `dev.exs` (the demo host) | 1.10 | 1.11, 1.12, 1.14, 1.16, 1.17 (seed data) |
| `config/test.exs` | 1.1 | 1.10 (`config :phoenix, :logger, false`) |
| `CHANGELOG.md` | 1.1 | every story |

## Lanes

From `scripts/lane_plan.py` over all 21 stories: serial 6.47M tokens, critical path 2.35M
(1.1, 1.2, 1.3, 1.13, 1.14, 1.17, 1.20), makespan 2.37M with 4 lanes. Release 2 is cut only after release 1
merges, so the lanes are planned per release:

| release | lane | stories, in order | waits on another lane for |
|---|---|---|---|
| 1 | A: store | 1.1, 1.2, 1.3, 1.5, 1.6, 1.8 | 1.5 on 1.4 |
| 1 | B: redaction, retention, screens, MCP | 1.4, 1.9, 1.11, 1.12, 1.19, 1.21 | 1.4 on 1.1; 1.9 on 1.2 and 1.3; 1.11 on 1.3 and 1.10 |
| 1 | C: dashboard, OpenTelemetry, crash isolation | 1.10, 1.7, 1.18 | 1.10 on 1.1; 1.7 on 1.5; 1.18 on 1.6, 1.8 and 1.9 |
| 2 | A: evals | 1.13, 1.14, 1.15 | none |
| 2 | B: eval screens, MCP eval tools | 1.16, 1.17, 1.20 | 1.16 on 1.13; 1.17 on 1.14 |

The waits that cost time: every lane waits for 1.1 (the skeleton), so lanes B and C start once
1.1 is pushed; lane C builds 1.10 while 1.2-1.5 land, then 1.7 after 1.5. A fourth lane in release 1
would only take 1.7 earlier, and 1.7 cannot start before 1.5 anyway. Lane A owns the master sync
before each release's PR.

How the lanes share one branch:

1. A story starts only when every story in its `dependencies` is on `origin/epic/cupel-r<n>`
   (`git fetch origin`, then `git log --oneline origin/epic/cupel-r<n> | grep -F " US-1.<n>: "`;
   the trailing colon keeps US-1.1 from matching US-1.12).
2. Commit the story with a subject that starts `US-1.<n>: `, then
   `git pull --no-rebase origin epic/cupel-r<n>` before the push. A hub-file conflict keeps
   both sides' additions; the built assets are rebuilt from the merged source, never hand-merged.
   Then compile and run the story's tests again, commit the merge, and push.
3. A migration version is a module `Cupel.Migration.V<n>`, owned by its story (V1 by 1.2,
   V2 by 1.13), so two lanes never take one version.
4. After each push, post the story id and the pushed SHA on the loopctl channel under key
   `lane:cupel:epic-1-<lane>`; a waiting lane reads that slot instead of polling git.
5. A red push run is its pusher's to fix at once.

## Names every story uses

| thing | name |
|---|---|
| OTP app / top module | `:cupel` / `Cupel` (`lib/cupel.ex`): `use Supervisor`; host adds `{Cupel, repo: MyApp.Repo, ...}` |
| configuration | `Cupel.Config` (`lib/cupel/config.ex`): `validate!/1` returns `%Cupel.Config{}` (each story adds its keys to `@schema`); read with `Cupel.Config.get/1` by instance name (stored once in `:persistent_term` under `{Cupel.Config, name}` at start), `get/0` = `get(Cupel)`, so tests start their own named instance |
| migration | `Cupel.Migration` (`lib/cupel/migration.ex`): `up(version: n)` / `down(version: n)`; idempotent (`create_if_not_exists`, `IF NOT EXISTS`) |
| span schema | `Cupel.Span` (`lib/cupel/span.ex`), table `cupel_spans` |
| store | `Cupel.Store` (`lib/cupel/store.ex`): `insert_all/1,2`, `list_traces/1`, `count_traces/1`, `get_trace/2` (returns `{:ok, %{spans: spans, truncated: boolean}}`, at most `opts[:max_spans]` spans, default 2,000), `trace_totals/2` (1.11); every function takes `opts[:config]` (default: the instance started as `Cupel`); failures return `{:error, :not_started \| :timeout \| :unavailable}` |
| redaction | `Cupel.Redactor` behaviour (`redact(span_map, opts) :: span_map`); `Redactor.run/2` returns `{:ok, map} \| {:error, {module, reason}}`, and a span whose redaction fails is dropped, never stored unredacted; built-ins `Cupel.Redactor.DropKeys`, `.Mask`, `.HashContent`; config key `:redactors` |
| writer | `Cupel.Writer` (`lib/cupel/writer.ex`), one per node, registered under `Cupel.Writer`; entry point `Writer.enqueue(span_map, opts \\ [])`, which never raises when no writer runs |
| instrumentation | `Cupel.trace/3`, `Cupel.span/3`, `Cupel.record_llm_call/1`, `Cupel.annotate/1` (sets model, tokens and output on the current span), `Cupel.Context` (`current/0`, `attach/1`); a `:sink` option on 1.6 and 1.7 lets a test capture spans without a writer, and their `:instance` option (default `Cupel`, inherited from the parent context like `:scope`) picks the named instance's writer and its `writer_buffer_size` mailbox bound for the default sink |
| OpenTelemetry | `Cupel.OpenTelemetry.Exporter` (`lib/cupel/open_telemetry/exporter.ex`), compiled only with `:opentelemetry` loaded |
| cost | `Cupel.Cost` (`lib/cupel/cost.ex`): `compute(span_map, prices) :: Decimal.t() \| nil`, `apply/3` (the writer step); config key `:prices` |
| pruner | `Cupel.Pruner` (`lib/cupel/pruner.ex`), `prune/2`; deletes by `started_at` only |
| datasets | `Cupel.Datasets` (`lib/cupel/datasets.ex`), `get_dataset_by_name/3`; schemas `Cupel.Dataset` (`cupel_datasets`), `Cupel.Example` (`cupel_examples`, `unwrap/1`); migration version 2 creates all four eval tables |
| evals | `Cupel.Evals` (`lib/cupel/evals.ex`), `summary/2`, `compare/3`, `Cupel.Evals.CLI` (the mix task's body); schemas `Cupel.Experiment` (`cupel_experiments`), `Cupel.Result` (`cupel_results`); `Cupel.Scorer` behaviour with `name/1`; `Cupel.Scorers.ExactMatch`, `.Contains`, `.JsonMatch`, `.Judge`; host eval modules declare `use Cupel.Eval, dataset: ..., scorers: [...], task_version: ...` and define only `task/1` (the macro generates `dataset/0`, `scorers/0`, `task_version/0`); config keys `eval_concurrency` (4), `eval_timeout_ms` (60000), `now` (0-arity clock, default `&DateTime.utc_now/0`, read by spans, results, the eval run and the MCP endpoint; gap analysis G5, G11) |
| dashboard config | `:dashboard_query_timeout` (5000 ms), `:dashboard_store` (default `Cupel.Store`; tests use `Cupel.Test.ScriptedStore`) |
| dashboard helpers (1.11, used by 1.12 and 1.16) | `Cupel.Web.Load` (`lib/cupel/web/load.ex`): `result(socket, store_result, opts \\ [])`, `opts[:timeout_message]` replacing the timeout flash; `Cupel.Web.Format` (`lib/cupel/web/format.ex`) |
| element ids (shared) | `cupel-nav-traces`, `cupel-nav-datasets` (1.16), `cupel-nav-experiments` (1.17), `flash-error`, `cupel-span-panel` (1.12) |
| router macro | `Cupel.Router.cupel_dashboard(path, opts)`, `Cupel.Router.cupel_mcp(path, opts)` (1.19) (`lib/cupel/router.ex`) |
| MCP tools | `search_traces`, `get_trace`, `usage_summary` (1.19); `list_datasets`, `add_span_to_dataset`, `list_experiments`, `experiment_summary`, `compare_experiments` (1.20); `load_guide` on every mount, `describe_tables` and `query_sql` on a dev mount only (1.21) |
| resolver | `Cupel.Resolver` behaviour: `user(conn) :: term` (who is asking, from the host's own session), `can_view?(user) :: boolean`, `scopes(user) :: :all \| [String.t()]`, optional `can_edit?(user) :: boolean` (default: every viewer may edit; hardening #11 item 22) |
| LiveViews | `Cupel.Web.TraceListLive`, `TraceDetailLive`, `DatasetListLive`, `DatasetLive`, `ExperimentListLive`, `ExperimentLive`, `ExperimentCompareLive` (`lib/cupel/web/live/`) |
| routes (under the mount path) | `/` trace list, `/traces/:trace_id`, `/datasets`, `/datasets/:id`, `/experiments`, `/experiments/:id`, `/experiments/compare?a=:id&b=:id` |
| telemetry events | `[:cupel, :writer, :flush]`, `[:cupel, :writer, :dropped]`, `[:cupel, :writer, :insert_error]` (gap analysis G6: one per failed insert attempt, metadata `reason` kind, `attempt`, `backoff_ms`), `[:cupel, :pruner, :run]`, `[:cupel, :eval, :example]`, `[:cupel, :internal_error]`, `[:cupel, :tree, :down]`, `[:cupel, :tree, :up]` (1.18), `[:cupel, :resolver, :error]` (1.10), `[:cupel, :mcp, :call]` (1.19); every event's metadata carries `name:`, the instance name, so a handler (and an async test) filters on it |
| test helpers | `Cupel.Test.Repo`, `Cupel.Test.FailingRepo`, `TimeoutRepo`, `PagedFailingRepo` (1.3), `Cupel.DataCase`, `Cupel.ConnCase` (1.10), `Cupel.Fixtures.config/1`, `span/1`, `trace/1` (spans sharing a trace id; fixtures return maps and insert nothing), `dataset/1` (1.13), `example/1`, `experiment/1`, `result/1` (1.14), `test/support/` |
| demo host | `dev.exs`, run with `mix dev`: a Phoenix endpoint on port 4040 with the dashboard at `/cupel` and seeded traces |
| fixed strings | "No traces yet. Cupel records a trace the first time your app calls `Cupel.trace/3` or an instrumented LLM client." (1.11); "This trace has no spans, or they were pruned." (1.12); "Cupel needs a resolver before it can show this page." (1.10); "You do not have access to Cupel. Ask whoever runs this app to grant it." (1.10); "Cupel could not reach the database. Try again in a moment." (1.11); no-scopes string "Your access to Cupel covers no scopes, so there is nothing to show here. Ask whoever runs this app to grant you a scope." (1.11, 1.16, 1.17; owner may change) |

## Shared screen rules

Every paginated screen (1.11, 1.16, 1.17): a `?page=` past the last page while the count is positive moves to the last page with `push_patch` (LiveView 1.2 applies a `push_patch` made inside `mount`, so a first load lands on the last page too, with no redirect), never an empty state. A viewer with `@cupel_scopes == []` gets no store call, the no-scopes string in the screen's empty element, and no filter form or pagination controls.

## Failure design

1. **What happens during a partition?** Cupel's only remote is the host's Postgres. The
   writer keeps its buffer while the database is unreachable, retries with jittered backoff
   (0.5-1 s doubling to 15-30 s, `Cupel.Backoff`), and past the bound drops the oldest spans, counting them in
   `[:cupel, :writer, :dropped]`. The host's process only sends a message; it never waits on,
   or fails because of, Cupel. The dashboard shows the database error as a flash and keeps
   the last page it loaded.
2. **Where does the state live?** Spans, datasets, examples, experiments and results live in
   Postgres. Unflushed spans live in the writer's memory and are lost when the node dies (at most
   one batch or one flush interval). Configuration lives in `:persistent_term`, written once when
   `Cupel` starts. Nothing else is cached.
3. **Can a retry do the same thing twice?** Span insert: `ON CONFLICT (trace_id, span_id) DO
   NOTHING`. Result insert: unique `(experiment_id, example_id)`, so re-running an experiment
   fills only missing examples. Copying a span into a dataset: unique `(dataset_id,
   source_trace_id, source_span_id)`, since a span id is unique only within its trace. Pruner delete: idempotent. The migration: idempotent.
4. **What happens when the connection is slow?** Writer insert timeout 15 s; the buffer is
   bounded at 10,000 spans. Dashboard queries run with a 5 s timeout and indexed filters; a
   timeout shows "Cupel could not load this page in time. Narrow the time range and try
   again." on the trace list, and "Cupel could not load this page in time. Try again in a
   moment." on screens with no time range. An eval example times out after 60 s and is stored as an error result.
5. **Where is our unit of work running, and how do we reach it?** Writer and pruner run under
   the `Cupel` supervisor on every node of the host. The dashboard reads Postgres, so any
   node serves any trace. An experiment runs in the process that started it; its results are
   rows, so any node shows its progress.

## User journey

1. **Start and end.** The user is a developer of the host app. They start with an LLM feature
   that misbehaved for a customer ("the assistant did not create the ticket"). They finish
   having seen the exact messages, tool calls and model of that request, and, in release 2,
   having copied it into a dataset and run an experiment that shows whether a prompt change
   fixes it without breaking the other examples.
2. **Old way vs new way.** Today they read logs and hand-built eval mix tasks (HomeCareBilling:
   `HomeCareBilling.Mcp.Eval`, `mix hcb.paper_capture.eval`). Cupel does not retire them in
   this repo; HCB adopts it in an HCB epic. The one entry point is the trace list at the mount
   path.
3. **Inputs mapped to the source.** A span's fields come from the instrumentation: OpenTelemetry
   GenAI attributes (`gen_ai.request.model`, `gen_ai.usage.input_tokens`, ...) or OpenInference
   attributes (`llm.model_name`, `llm.token_count.prompt`, `input.value`, ...), or the arguments
   of `Cupel.record_llm_call/1`. 1.7 fixes the mapping table.
4. **Precision.** Durations in microseconds, shown as ms with one decimal or s with two. Cost
   as `Decimal`, shown in USD with 4 decimals below $1, 2 above. Tokens as integers with
   thousands separators.
5. **Next step.** Trace list: open a trace. Trace detail: read the failing span; in release 2,
   "Add to dataset". Dataset: "Run experiment" shows the command to run. Experiment: "Compare
   with...".
6. **Their words.** Developer vocabulary: trace, span, model, tokens, cost, latency, dataset,
   example, experiment, score. Status labels "OK" and "Error".
7. **Numbers side by side.** Compare screen: two experiments' scores per example in adjacent
   columns, with the difference.
8. **Warnings they can act on.** "No redactor is configured. Message content is stored as
   sent." (boot log and a banner on the trace list, 1.4 and 1.11) tells them to set
   `:redactors`. `No price for model "X": cost is blank.` tells them to add it to `:prices`.
9. **Phone width.** At 390 px the trace list and detail are readable (one column, span tree
   collapses to a list); comparing experiments is desktop only and says so.

MCP parity (1.19-1.21): trace list and detail → `search_traces`, `get_trace`; usage by model → `usage_summary`; datasets → `list_datasets`; Add to dataset → `add_span_to_dataset`; experiments and results → `list_experiments`, `experiment_summary`; compare → `compare_experiments`. Deleting an example stays on the dashboard only (1.20 non-goals). There is no REST API.

## Design principles

Cupel is a public library, so it follows the Elixir library guidelines
(https://hexdocs.pm/elixir/library-guidelines.html) and these rules. Every story is built to them,
and a review finding against one is fixed in the story that broke it.

1. **No application environment.** Library code never calls `Application.get_env/2`,
   `fetch_env/2` or `compile_env/2`. Every setting arrives as an option on the child spec
   (`{Cupel, repo: ..., redactors: [...], prices: %{...}}`), the router macro, or the
   function call, and is validated by `Cupel.Config`. CI enforces it with
   `git grep -nE 'Application\.(get|fetch|compile)_env' -- lib/`, which must find nothing
   (1.1 adds the step).
2. **Dependency injection, never global state.** Each collaborator is an option backed by a
   behaviour with a default: the repo, the store (`:dashboard_store`), the sink (`:sink`), the
   writer's insert (`:insert_fun`), the judge (`judge_fn`), the clock (`:now`, a
   0-arity function defaulting to `DateTime.utc_now/0`). A test passes its own and runs
   `async: true`.
3. **Declarative surface.** The host declares data; Cupel turns it into behaviour. The child
   spec, `cupel_dashboard "/cupel", resolver: MyApp.CupelResolver`, redactors and
   prices as lists and maps, and eval modules as `use Cupel.Eval, dataset: ..., scorers: [...]`
   with only `task/1` written as code. Options are validated where they are declared: at compile
   time for `use` and the router macro, at start for the child spec, with an error naming the
   option.
4. **Functional core, processes at the edge.** Attribute mapping, redaction, cost, the scope rule
   and scorers are pure functions over plain maps, unit-tested without a process or a database.
   Processes exist only for runtime concerns: the writer (batching), the pruner (schedule) and an
   eval run (concurrency). No process is started for code organisation.
5. **Public API is small and documented.** Everything outside `Cupel`, `Cupel.Context`,
   `Cupel.Router`, `Cupel.Migration`, `Cupel.Redactor` and its built-ins
   (`Cupel.Redactor.DropKeys`, `.Mask`, `.HashContent`), `Cupel.Resolver`, `Cupel.Scorer` and
   its built-ins (`Cupel.Scorers.ExactMatch`, `.Contains`, `.JsonMatch`, `.Judge`),
   `Cupel.Eval`, `Cupel.Datasets`, `Cupel.Evals`, the structs they return and a scorer
   receives (`Cupel.Dataset`, `Cupel.Example`, `Cupel.Experiment`, `Cupel.Result`) and
   `Cupel.OpenTelemetry.Exporter` is `@moduledoc false`. Each module on this list has a
   `@moduledoc`, and each of its public functions a `@spec` and a `@doc` (or `@doc false`
   for a helper only Cupel calls). Public functions return `{:ok, _} | {:error, reason}` with documented
   reasons; only functions ending in `!` raise.
6. **Let it crash inside, never into the host.** Cupel's work tree (writer, pruner)
   restarts at most 3 times in 5 s; past that it exits, and `Cupel.Guardian` restarts it
   after a jittered exponential delay (1 s doubling to 5 min, reset after 60 s up), so it never
   restart-loops inside the host's supervisor, never spends the host's intensity, and comes back
   by itself. Meanwhile every entry point drops spans and returns. Every retry in Cupel,
   database or restart, goes through `Cupel.Backoff` with jitter, so nodes never retry in
   lock step. No public function raises
   because of Cupel's own code (only the host's own exception leaves `trace/3` and
   `span/3`). Span size, the writer's mailbox (messages and bytes) and buffer, and each stored field are bounded, so it
   cannot exhaust the host's memory; truncation runs after redaction, never before. Inside, a crashed writer, pruner or eval task is simply restarted
   or recorded as an error. US-1.18 owns this; every other story keeps to it.
7. **Telemetry, not logging, for runtime signals.** Drops, flushes, prunes and eval progress are
   `:telemetry` events the host can attach to; `Logger` is used only for the two configuration
   warnings (no redactor, unpriced model), each logged once.

## What "done" means, for every story

1. Every acceptance criterion is named by a test case's `verifies`, and that test passes.
2. `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict` and
   `mix dialyzer` pass; every public function has `@spec` and `@doc`.
3. No test writes global state (`Application.put_env`, `System.put_env`, `:persistent_term.put`
   outside `Cupel.Config`'s start-up write): configuration is passed in, and a test builds
   its own `%Cupel.Config{}`.
4. Every query that reads spans or traces filters by the viewer's scopes when the resolver
   returns a list, with a test that a span in another scope is never returned.
5. A story with a screen has been driven in a real browser against `mix dev`, through its
   success, empty and error states, at 1440 px and 390 px, and the screenshots were read.
6. Every list it adds is paginated (default 50).
7. No new runtime dependency unless `docs/DESIGN.md` § Dependencies lists it.
8. The story's code follows `## Design principles` above: no application environment, every
   collaborator injected, options declared and validated where they are declared, pure core.

## Which layer proves what

| what | layer |
|---|---|
| pure rules: redaction, cost, attribute mapping, scorers, config validation | unit |
| store, migration, writer, pruner, datasets, evals persistence, scope isolation | data-layer test (`Cupel.DataCase`, a real Postgres) |
| screen states, filters, pagination, resolver refusals | LiveView test (`Cupel.ConnCase`, `Phoenix.LiveViewTest`) targeting element ids |
| what only a browser sees: phone-width layout, the span tree's expand and collapse | one Playwright spec per screen story, in `e2e/`, against `mix dev` |
| OpenTelemetry SDK, the host's LLM client | the exporter's `export/4` called directly with span records (configuring the SDK is global state); the judge function is a test function, never the network |
