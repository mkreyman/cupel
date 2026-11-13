# Cupel

LLM tracing and evaluation for Elixir and Phoenix applications, stored in your own
Postgres and viewed in a LiveView dashboard mounted in your own router.

Cupel records each LLM call, tool call and agent step as a span, keeps it in
the host application's database (with redaction applied before anything is
written), and lets you turn real traces into datasets and run experiments over
them with scorers.

It reads OpenTelemetry GenAI spans, so it works with ReqLLM, LangChain,
agent_obs, or a hand-written client. Because it emits and reads standard spans,
you can still send the same traces to Arize Phoenix or Langfuse.

## Installation

```elixir
def deps do
  [{:cupel, github: "mkreyman/cupel"}]
end
```

Create Cupel's tables with a migration in your own repo (`mix ecto.gen.migration add_cupel`).
Call `up` and `down` from `up/0` and `down/0`, not from `change/0`. Version 1 holds traces;
version 2 adds the eval tables (datasets, examples, experiments, results) in a second migration:

```elixir
defmodule MyApp.Repo.Migrations.AddCupel do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 1)
  def down, do: Cupel.Migration.down(version: 1)
end

defmodule MyApp.Repo.Migrations.AddCupelEvals do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 2)
  def down, do: Cupel.Migration.down(version: 2)
end
```

`up(version: 2)` also applies version 1 when it is missing, and `down(version: 2)` removes
only the eval tables.

Pass `prefix: "cupel"` to both calls to keep the tables in their own Postgres schema, and
give Cupel the same `prefix:` option.

Then add Cupel to your application's supervision tree, after your repo:

```elixir
children = [
  MyApp.Repo,
  {Cupel, repo: MyApp.Repo}
]
```

## Evals

Keep examples in a dataset (`Cupel.Datasets`, often copied from real spans), then declare
an eval and run it:

```elixir
defmodule MyApp.TicketEval do
  use Cupel.Eval,
    dataset: {"acme", "support-tickets"},
    scorers: [Cupel.Scorers.ExactMatch, {Cupel.Scorers.Contains, case_sensitive: true}],
    task_version: "prompt-v2"

  @impl Cupel.Eval
  def task(%{"q" => q}), do: MyApp.Assistant.answer(q)
end
```

```sh
mix cupel.eval MyApp.TicketEval [--name NAME] [--concurrency 4] [--timeout 60000]
```

Each example's result is stored as it finishes, so running the same command again resumes
the experiment and runs only the examples without a result. Change `task_version` (or pass
`--name`) to start a new experiment.

## Connecting a coding agent (MCP)

Mount the MCP endpoint in your router, behind the pipeline that authenticates your API
callers. Access is decided by the same resolver as the dashboard, and every tool sees
only the viewer's scopes:

```elixir
scope "/" do
  pipe_through [:api, :require_api_token]
  cupel_mcp "/cupel/mcp", resolver: MyAppWeb.CupelResolver
end
```

A request that carries an `Origin` header (a browser sends one) is answered only when that
origin's host and port are the request's own; any other gets HTTP 403, so a web page cannot
reach a local endpoint by DNS rebinding. Agents and `curl` send no `Origin` and pass. List
the browser origins you trust with `allowed_origins: ["https://app.example.com"]`.

The trace tools are `search_traces`, `get_trace` and `usage_summary`. The eval tools are
`list_datasets`, `add_span_to_dataset` (the only tool that writes: it copies a span into a
dataset), `list_experiments`, `experiment_summary` and `compare_experiments`, which by
default returns only the examples whose scores changed between two experiments.
`load_guide` returns a markdown guide (`traces` or `evals`) on which tool answers which
question. Span input and output, and example inputs, expected values and outputs, stay out
of tool results unless you start Cupel with `mcp_include_content: true`, and each result
is capped at `mcp_max_result_bytes` (default 32,768).

On a development host, mount with `allow_dev: true` and connect Claude Code with:

```sh
claude mcp add --transport http cupel http://127.0.0.1:4000/cupel/mcp
```

A mount that lets viewers in through `allow_dev: true` in `:dev` also offers
`describe_tables` and `query_sql`, which runs one read-only `SELECT` over Cupel's tables
(in a rolled-back `READ ONLY` transaction, with the dashboard query timeout; it refuses your
own tables, the system catalogs, non-built-in functions and functions that read files or
other databases), and the `sql` guide. Every viewer of such a mount already sees every scope; a router compiled
in any other environment never lists these tools.

To teach Claude Code about Cupel without an MCP round trip, write a skill holding the
same guides:

```sh
mix cupel.gen.skill          # writes .claude/skills/cupel/SKILL.md
mix cupel.gen.skill --force  # overwrites it
```

On a production host, send the header your API pipeline expects:

```sh
claude mcp add --transport http cupel https://myapp.example/cupel/mcp \
  --header "Authorization: Bearer <token>"
```

Status: in development. See `docs/DESIGN.md` and `docs/user_stories/`.

License: Apache-2.0.
