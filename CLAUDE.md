# Cupel

Cupel is a public Elixir library: LLM tracing and evals stored in the host application's own
Postgres, a LiveView dashboard mounted in the host's router, and an MCP endpoint for coding
agents. Read `docs/DESIGN.md` and `docs/user_stories/epic_1_cupel_v0/README.md` before any code;
the README's `## Design principles`, names table and hub-file table are binding.

## Library rules (CI and review enforce them)

1. **No application environment in `lib/`.** No `Application.get_env/fetch_env/compile_env`;
   CI fails on `git grep -nE 'Application\.(get|fetch|compile)_env' -- lib/`. Every setting is an
   option validated by `Cupel.Config` (child spec), the router macro (compile time) or the call.
2. **Dependency injection, never global state.** Repo, store, sink, `insert_fun`, judge, clock
   (`:now`), `send_after`, `rand` are options with defaults. The only `:persistent_term` write is
   `Cupel.Config.put/1`, called from `Cupel.init/1`, keyed by instance name.
3. **Tests are `async: true` and never sleep on a timer.** A test starts its own named instance
   (`Cupel.DataCase.unique_name/0`), builds its own config (`Cupel.Fixtures.config/1`), and
   drives time through injected `:now` / `send_after` functions. No `Application.put_env`,
   `System.put_env` or `Process.sleep` to wait for a timer. Telemetry handlers filter on the
   event's `name:` metadata.
4. **No public function raises because of Cupel's own code.** Public functions return
   `{:ok, _} | {:error, reason}`; only `!` functions raise. Every retry goes through
   `Cupel.Backoff` (jittered).
5. **Functional core, processes only at the edge** (writer, pruner, Guardian, eval run).
6. **Small public API.** Everything outside the modules listed in the README's design principle 5
   is `@moduledoc false`. That list includes `Cupel.Context`, because a host calls
   `Cupel.Context.attach/1` to carry a trace into another process. Every public function has
   `@spec` and `@doc`.
7. **Telemetry, not Logger,** for runtime signals; Logger only for the two config warnings.
8. **Dependencies:** only those in `docs/DESIGN.md` § Dependencies. A new one needs the check
   written there (active, widely used, not writable in under a day).

## Working here

- Stories are built on `epic/cupel-r<n>`, one commit per story with subject `US-1.<n>: ...`,
  following the README `## Lanes` protocol (`git pull --no-rebase` before push, post the SHA on
  the loopctl channel key `lane:cupel:epic-1-<lane>`).
- Each story appends to `CHANGELOG.md` under `## Unreleased`.
- Develop on Elixir 1.20 / OTP 28 (`.tool-versions`). `mix.exs` requires `~> 1.17`; CI tests
  1.20/28 on Postgres 16 (every gate) and 1.17/26 on Postgres 12, plus a lowest-deps job
  (`CUPEL_LOWEST_DEPS=1` pins each runtime dependency, the optional OpenTelemetry ones
  included, at its floor; dev- and test-only deps resolve to their newest allowed version).
- Test database: `DATABASE_URL` (default `postgres://postgres:postgres@localhost/cupel_test`).
  `test/test_helper.exs` creates and migrates it from `test/support/migrations`.
- Fast ladder while working: `mix format`, `mix compile --warnings-as-errors`, targeted
  `mix test <files>`, `mix credo --strict`, `mix dialyzer` when a spec moved. The commit hook
  runs the full gate.
- A story with a screen is driven in a real browser against `mix dev` (port 4040) at 1440 px
  and 390 px before it is done.
