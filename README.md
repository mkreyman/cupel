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
  [{:cupel, "~> 0.1"}]
end
```

Cupel needs Elixir 1.17 or later on OTP 26 or later, and PostgreSQL 12 or later (the pruner
uses a `MATERIALIZED` common table expression). CI tests the oldest and newest of each, and
once with every runtime dependency, the optional OpenTelemetry ones included, at the lowest
version `mix.exs` allows.

It also needs Phoenix LiveView 1.2.17 or a later 1.2 release (`~> 1.2.17`). The dashboard
ships its own prebuilt LiveView 1.2 client, so the server library must be the same minor
release, and releases before 1.2.17 let a crafted join skip the `on_mount` hook that checks
access to the dashboard (CVE-2026-126334, CVE-2026-147458). A host on LiveView 1.1 cannot
resolve Cupel's dependencies; upgrade it to 1.2 first. LiveView 1.3 is refused until Cupel
ships a client built for it.

What the upgrade from LiveView 1.1 touched in a Phoenix 1.8 application:

- `mix deps.update phoenix_live_view` also unlocks LiveView's optional `igniter` dependency
  tree, which can move `req` and `finch`. To move LiveView alone, change only its line in
  `mix.lock`.
- `type` is no longer a global attribute. A component that takes `type="submit"` through a
  `:global` attribute warns until the attribute has `include: ~w(type)`, which fails a build
  that uses `--warnings-as-errors`.
- `Phoenix.LiveView.Tokenizer`, a private module that some HEEx linters use, is now
  `Phoenix.LiveView.TagEngine.Tokenizer`.
- `Phoenix.LiveViewTest` warns about each `phx-change` form that has no `id`.

Create Cupel's tables with a migration in your own repo (`mix ecto.gen.migration add_cupel`).
Call `up` and `down` from `up/0` and `down/0`, not from `change/0`. Version 1 holds traces;
version 2 adds the eval tables (datasets, examples, experiments, results) in a second migration;
version 3 adds the trace list's indexes, built `CONCURRENTLY` so a large table keeps taking
inserts, which needs a migration without a DDL transaction or migration lock; version 4 adds
the prompt-cache token columns, which this release of Cupel needs before it can store a span:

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

defmodule MyApp.Repo.Migrations.AddCupelTraceIndexes do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up, do: Cupel.Migration.up(version: 3)
  def down, do: Cupel.Migration.down(version: 3)
end

defmodule MyApp.Repo.Migrations.AddCupelCacheTokens do
  use Ecto.Migration

  def up, do: Cupel.Migration.up(version: 4)
  def down, do: Cupel.Migration.down(version: 4)
end
```

`up(version: 2)` also applies version 1 when it is missing, and `down(version: 2)` removes
only the eval tables. Without the two attributes, version 3 still builds on an empty
`cupel_spans` and raises naming them when the table holds rows.

Pass `prefix: "cupel"` to both calls to keep the tables in their own Postgres schema, and
give Cupel the same `prefix:` option. A prefix is a plain schema name: a letter or `_`, then
up to 62 letters, digits or `_`.

Then add Cupel to your application's supervision tree, after your repo:

```elixir
children = [
  MyApp.Repo,
  {Cupel, repo: MyApp.Repo}
]
```

Spans are written in batches, at most a second after they end. A script or release task
that exits right after its work calls `Cupel.flush()` first. While the database is
unreachable Cupel buffers up to `max_writer_bytes` (default 32 MiB, the batch being
inserted included) and drops the oldest spans past it; size it for the node, since an
instance can hold about twice that (the buffer, and the spans on their way to it).

## Recording calls

Wrap a call in `Cupel.trace/3` or `Cupel.span/3` and fill the open span with
`Cupel.annotate/1`. A span is an error when its function raises. A client that returns
`{:error, reason}` instead marks the span itself:

```elixir
def chat(feature, messages) do
  opts = [kind: :llm, attributes: %{"gen_ai.operation.name" => feature}]

  Cupel.span("anthropic.messages", opts, fn ->
    case MyApp.Anthropic.create(messages) do
      {:ok, reply} ->
        Cupel.annotate(
          model: reply.model,
          input_tokens: reply.usage.input_tokens,
          output_tokens: reply.usage.output_tokens,
          cache_read_tokens: reply.usage.cache_read_input_tokens,
          cache_write_tokens: reply.usage.cache_creation_input_tokens
        )

        {:ok, reply}

      {:error, reason} = error ->
        Cupel.annotate(error: reason)
        error
    end
  end)
end
```

The MCP tool `usage_summary` sums tokens and cost per model, name, scope, or an attribute that
names the call, here per feature with `group_by: "attribute:gen_ai.operation.name"`.

### Streaming

A streamed reply has no usage when the request returns: the counts arrive in the stream's
events. Read the stream inside the span and annotate from the event loop. Anthropic sends the
input counts in `message_start` and the output count, a running total, in `message_delta`:

```elixir
Cupel.span("anthropic.messages", [kind: :llm], fn ->
  Enum.each(MyApp.Anthropic.stream(messages), fn
    %{"type" => "message_start", "message" => %{"model" => model, "usage" => usage}} ->
      Cupel.annotate(
        model: model,
        input_tokens: usage["input_tokens"],
        cache_read_tokens: usage["cache_read_input_tokens"],
        cache_write_tokens: usage["cache_creation_input_tokens"]
      )

    %{"type" => "message_delta", "usage" => usage} ->
      Cupel.annotate(output_tokens: usage["output_tokens"])

    event ->
      handle_event(event)
  end)
end)
```

The loop must run in the process that opened the span: `Cupel.annotate/1` does nothing in
another one. A lazy stream returned from the span is read after the span has closed, and its
usage is lost.

### Cost

Cupel ships no prices. Give it yours, in USD per 1M tokens, as Decimals, integers or strings:

```elixir
{Cupel,
 repo: MyApp.Repo,
 prices: %{
   "my-model" => %{input: "3.00", output: "15.00", cache_read: "0.30", cache_write: "3.75"}
 }}
```

`input_tokens` counts only the input billed at the full price. Anthropic reports cached tokens
apart from it, as above. OpenAI counts them inside its prompt tokens, so subtract them. A span
with cached tokens whose model has no `cache_read` or `cache_write` price gets a blank cost
and one logged warning, never a cost that leaves them out. A sum over calls does leave such
a call out, and says so: `usage_summary` and `search_traces` return `unpriced_calls`, and the
dashboard shows the trace's cost with a `+`.

## Redaction

Configure redactors on the child spec; they run on every span in the process that
records it, before the span reaches Cupel's writer, so unredacted content never sits in a
Cupel process or reaches the database. Recording a span never waits on the database, but
it does wait on the redactors, which have no time limit: a slow pattern or a custom
redactor that loops delays the request that records the span. `Mask` drops a span rather
than run into PCRE's backtracking limit; a custom redactor must bound its own work.

```elixir
{Cupel,
 repo: MyApp.Repo,
 redactors: [
   {Cupel.Redactor.DropKeys, keys: ["api_key", "authorization"]},
   {Cupel.Redactor.Mask, patterns: [~r/[0-9]{3}-[0-9]{2}-[0-9]{4}/]},
   {Cupel.Redactor.HashContent, salt: "a secret of your own"}
 ]}
```

`Mask` and `HashContent` cover a span's input, output, attributes and error text;
`DropKeys` removes map entries from input, output and attributes (also inside strings that
hold a JSON object or array, such as tool-call arguments), and does not touch error
text. For spans Cupel captures itself (`Cupel.trace/3`, `Cupel.span/3`, eval tasks and
scorers), the error text and stack trace never quote the call's arguments or the value it
failed on: frames show arity, and an exception is described from its fields, each term
shown as its shape (`<binary>`, `<integer>`, ...), never from its message. That holds for
Elixir's exceptions and for your dependencies' (an `Ecto.InvalidChangesetError` quoting
the changeset, a `Postgrex.Error` quoting `Key (ssn)=(...)`). An exception's message is
stored as raised, cut to 1 KB, only when it was raised in your application's own code:
the top stack frame's module belongs to the application of the repo Cupel was started
with (`raise "..."` or your exception's `message/1` there). With no instance started, as
with `Cupel.Evals.score_example/3` or `Cupel.Scorers.Judge` called directly, no message
is kept. An error you pass to `Cupel.annotate/1` or `Cupel.record_llm_call/1` is stored as
you give it (a term that is not a string is inspected, so it can quote your data), and a
span that comes in through `Cupel.OpenTelemetry.Exporter` stores the OTel status message as your instrumentation set
it: `Mask` or `HashContent` cover that text, `DropKeys` does not. `HashContent` keeps a
short allowlist of attributes that name the call (model, provider, token counts, cost,
finish reason, request ids) readable. The same redactors run over the examples you add
with `Cupel.Datasets.add_example/3` and over every stored eval result (output, error and
scorer details), and each stored field is bounded by `max_field_bytes` (default 65,536).
A span, example or result whose redactor fails is never stored unredacted. With
`HashContent`, an added example's text is stored hashed, so an eval task cannot read it:
for evals over sensitive data, prefer `Mask` or `DropKeys` (see [Evals](#evals) for the
limit). See `Cupel.Redactor`.

## Retention

The pruner deletes spans older than `retention` (default `{30, :day}`). Datasets are
deliberate, curated copies, so the pruner never touches them: datasets, their examples
(also those copied from spans that have since been pruned) and experiment results are kept
until you delete them. Their content was redacted when it was stored.

## Evals

**Experimental.** Evals have not yet been used in a host application, so this part of the API
may change in any 0.x release.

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
mix cupel.eval MyApp.TicketEval [--name NAME] [--concurrency 4] [--timeout 60000] [--instance NAME] \
  [--fail-on-error] [--min-score helpful=0.8]
```

In CI, `--fail-on-error` exits 2 when an example errored or timed out, and each
`--min-score SCORER=X` exits 2 when that scorer's mean is below X. With either flag, an
experiment left unfinished (another run of it holds some examples) also exits 2, since its
counts cover only part of the dataset. Without them the task exits 0 even when examples fail.

Each example's result is stored as it finishes, so running the same command again resumes
the experiment and runs only the examples without a result. Change `task_version` (or pass
`--name`) to start a new experiment. `--instance` names the Cupel instance to run against
(the `name:` it was started with, e.g. `MyApp.Cupel`); without it the instance named
`Cupel` runs the eval.

An eval needs readable text. An application that stores its messages hashed (`HashContent`),
drops them (`DropKeys` with the key that holds the text, such as `content`) or never records
`:input` and `:output` cannot build a useful dataset from its own traces, and the examples it
adds by hand go through the same redactors. For evals over sensitive data, use redactors that
remove only the sensitive parts: `Mask`, or `DropKeys` with the keys that hold them.

## Connecting a coding agent (MCP)

Mount the MCP endpoint in your router, behind the pipeline that authenticates your API
callers. Access is decided by the same resolver as the dashboard, and every tool sees
only the viewer's scopes. `add_span_to_dataset`, the one tool that writes, also needs the
resolver's optional `can_edit?/1` to answer `true` when the resolver defines it:

```elixir
scope "/" do
  pipe_through [:api, :require_api_token]
  cupel_mcp "/cupel/mcp", resolver: MyAppWeb.CupelResolver
end
```

A request that carries an `Origin` header (a browser sends one) is answered only when that
origin is listed in `allowed_origins:`, or the request's host is loopback (`localhost`,
`127.0.0.0/8`, `::1`) and the origin is that same host and port; any other gets HTTP 403,
so a web page cannot reach a local endpoint by DNS rebinding (a non-loopback `Host` names
whatever the attacker's DNS points at, so it proves nothing). Agents and `curl` send no `Origin` and pass. List
the browser origins you trust with `allowed_origins: ["https://app.example.com"]`.

The trace tools are `search_traces`, `get_trace` and `usage_summary`. The eval tools are
`list_datasets`, `add_span_to_dataset` (the only tool that writes: it copies a span into a
dataset), `list_experiments`, `experiment_summary` and `compare_experiments`, which by
default returns only the examples whose scores changed between two experiments.
`load_guide` returns a markdown guide (`traces` or `evals`) on which tool answers which
question. Span input and output, and example inputs, expected values and outputs, stay out
of tool results unless you start Cupel with `mcp_include_content: true` (the dev-only
`query_sql` refuses to run without it). The attribute values `usage_summary` groups by are
returned either way: keep text out of `gen_ai.operation.name`, `gen_ai.output.type`, the
finish and stop reasons and the HTTP status attributes. Each
result or error text is capped at
`mcp_max_result_bytes` (default 32,768).

On a development host, mount with `allow_dev: true` and connect Claude Code with the
loopback address (`allow_dev` lets in only a request whose host and peer address are both
loopback, so a dev server bound to `0.0.0.0` stays closed to other machines; behind a
proxy, use a resolver):

```sh
claude mcp add --transport http cupel http://127.0.0.1:4000/cupel/mcp
```

A mount that lets viewers in through `allow_dev: true` in `:dev` also offers
`describe_tables` and `query_sql`, which runs one read-only `SELECT` over Cupel's tables
(in a rolled-back `READ ONLY` transaction, with the dashboard query timeout; it refuses your
own tables, the system catalogs, non-built-in functions and functions that read files or
other databases), and the `sql` guide. Every viewer of such a mount already sees every scope;
a router compiled in any other environment never lists these tools.

By default only Cupel's own checks enforce that limit: a statement that got past them could
read whatever the application's database user can. To have PostgreSQL enforce it, give
`query_sql` a login of its own. Create a role that can read Cupel's tables and nothing else
(with your schema, if Cupel does not use `public`):

```sql
CREATE ROLE cupel_reader LOGIN PASSWORD 'choose-one';
GRANT USAGE ON SCHEMA public TO cupel_reader;
GRANT SELECT ON cupel_spans, cupel_datasets, cupel_examples, cupel_experiments, cupel_results
  TO cupel_reader;
```

Then add a repo that logs in as that role, start it before Cupel, and name it:

```elixir
defmodule MyApp.CupelReaderRepo do
  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres, read_only: true
end

# config/dev.exs
config :my_app, MyApp.CupelReaderRepo,
  url: "postgres://cupel_reader:choose-one@localhost/my_app_dev",
  pool_size: 1

# application.ex, in development
MyApp.CupelReaderRepo,
{Cupel, repo: MyApp.Repo, mcp_include_content: true, query_sql_repo: MyApp.CupelReaderRepo}
```

`query_sql` refuses a login that can do more: a superuser, a member of another role, the owner
of a table (your application's own login, usually), or one granted other tables. It does not
check grants on functions, or write grants on Cupel's own tables. The role can still use what
your database grants to `PUBLIC`. That includes your `SECURITY DEFINER` functions, which
`PUBLIC` may execute unless you revoke it.

Without `query_sql_repo`, do not combine `allow_dev: true` with `mcp_include_content: true` on
a database that holds real data.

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

Status: 0.1, the first public release. The API can change before 1.0; every change is listed
in `CHANGELOG.md`. Report a security problem privately, as
[SECURITY.md](SECURITY.md) says.

License: Apache-2.0.
