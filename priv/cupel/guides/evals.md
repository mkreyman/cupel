# Cupel evals

Evals turn real traces into test cases: a dataset holds examples (an input and, when
known, the expected output), an experiment runs the app's task over a dataset and scores
each output, and two experiments are compared side by side.

## The loop

1. Find the failing calls: `search_traces` with `status: "error"`, then `get_trace` with
   a `span_id` to read one call.
2. Add each one to a dataset: `add_span_to_dataset` with its `trace_id`, `span_id` and a
   `dataset_name` (created in the span's scope when it does not exist) or a `dataset_id`
   from `list_datasets`. Adding the same span again returns the existing example
   (`outcome: "existing"`).
3. Run the experiment yourself with the app's eval module: `mix cupel.eval MyApp.SomeEval`.
   The module declares `use Cupel.Eval, dataset: {"scope", "name"}, scorers: [...]`
   (`dataset: "name"` for a dataset with no scope). Change the prompt or the model, set a
   new `task_version`, and run it again.
4. Read the results: `list_experiments` (filter by `dataset_id`) for the ids and their
   status (`running`, `finished`, or `stopped` when its process went away; run the same
   command again to finish it), `experiment_summary` for counts and the mean score per
   scorer.
5. See what changed: `compare_experiments` with `a_id` (before) and `b_id` (after). By
   default it returns only the examples where some scorer's score differs, at most
   `limit` (20); `more: true` means further changed examples exist. Set
   `only_changed: false` for every example.

Inputs, expected values and outputs read "omitted: mcp_include_content is false" unless the
app sets `mcp_include_content: true`; scores are always returned. Starting an experiment
and deleting examples are not tools: the run belongs to the app's process, and examples
are deleted on the dashboard.

## Cost and latency

`usage_summary` with `group_by: "name"` shows the features whose cost or p95 latency a
cheaper model or a shorter prompt should improve. Record those numbers before the change
and compare after it, next to `compare_experiments`.
