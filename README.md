# Sightline

LLM tracing and evaluation for Elixir and Phoenix applications, stored in your own
Postgres and viewed in a LiveView dashboard mounted in your own router.

Sightline records each LLM call, tool call and agent step as a span, keeps it in
the host application's database (with redaction applied before anything is
written), and lets you turn real traces into datasets and run experiments over
them with scorers.

It reads OpenTelemetry GenAI spans, so it works with ReqLLM, LangChain,
agent_obs, or a hand-written client. Because it emits and reads standard spans,
you can still send the same traces to Arize Phoenix or Langfuse.

Status: design. See `docs/DESIGN.md` and `docs/user_stories/`.

License: Apache-2.0.
