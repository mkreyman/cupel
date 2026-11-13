# Cupel evals

Evals turn real traces into test cases: a dataset holds examples (an input and, when
known, the expected output), an experiment runs the app's task over a dataset and scores
each output, and two experiments are compared side by side.

## What this version offers

Datasets, experiments and scorers come in Cupel's next release, with their own tools on
this server. Until then this server has no eval tools. To prepare for them with what
exists now:

- Use `search_traces` with `status: "error"` to collect the failing calls that a dataset
  should cover, and note their `trace_id` and `span_id`.
- Use `usage_summary` with `group_by: "name"` to find the features whose cost or p95
  latency an experiment should improve, and record today's numbers as the baseline.
- Use `get_trace` with a `span_id` to read one call's input and output (when the app
  allows content) and decide what the expected output should have been.
