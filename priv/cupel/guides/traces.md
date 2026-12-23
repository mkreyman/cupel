# Cupel traces

Cupel stores this app's LLM calls as spans in the app's own Postgres. A trace is one unit
of work (a request, a job, an agent run): a root span and its children. An `llm` span is
one model call with its model, tokens, cost and latency.

## Which tool answers which question

| Question | Tool |
|---|---|
| Where do tokens and cost go? Which model or feature costs most? | `usage_summary` with `group_by` `model`, `name`, `scope` or `attribute:<key>` (such as `attribute:gen_ai.operation.name`) |
| Which calls failed, or were slow, in the last hour or day? | `search_traces` with `status: "error"` or `since` |
| What happened inside one request? | `get_trace` with its `trace_id` |
| What did the model receive and answer? | `get_trace` with `trace_id` and `span_id` (content only when the app allows it) |
| A question the fixed tools do not cover | `query_sql` (dev server only; `load_guide` topic `sql`) |

Start wide and narrow down: `usage_summary` for the big picture, `search_traces` to find
examples, `get_trace` for one of them.

## What a span holds

- `trace_id`, `span_id`, `parent_span_id`: the tree. The root has no parent.
- `kind`: `llm`, `tool`, `agent`, `chain`, `retriever`, `embedding` or `other`.
- `name`: what the app called the step, such as `support-agent` or `chat gpt-4o`.
- `scope`: the tenant or area the trace belongs to; set on the root, inherited by children.
- `model`, `provider`, `input_tokens`, `output_tokens`, `cost` (USD, a decimal string; blank
  when the app has no price for the model or for its cached tokens).
- `cache_read_tokens`, `cache_write_tokens`: prompt-cache tokens. `input_tokens` leaves them
  out, so add the three for the size of a prompt. A trace's `total_tokens` counts them all.
- `unpriced_calls` (traces and usage rows): calls with tokens but no cost. Above 0, the summed
  `cost` is too low: it leaves them out.
- `status` (`ok` or `error`) and `error`, the error text. The error text can quote the
  content, so tool results show it only when the app sets `mcp_include_content`.
- `started_at` and the duration (`duration_ms` in tool results).
- `input`, `output`, `attributes`: the content. Redacted before storage, and left out of
  tool results unless the app sets `mcp_include_content`.

## Reading the results

- Costs are decimal strings: compare them as numbers, not as text.
- A result too large for the app's byte cap keeps the rows that fit and says
  `"truncated": true`. Narrow the request (a shorter `since`, a filter, a smaller `limit`).
- `get_trace` says `"truncated": true` when the trace has more spans than one answer holds.
- You see only the scopes the app's resolver grants you. A trace you cannot see is
  reported as not found.
