# Cupel evals

Evals turn real traces into test cases: a dataset holds examples (an input and, when
known, the expected output), an experiment runs the app's task over a dataset and scores
each output, and two experiments are compared side by side.

Evals are experimental: the API may change in any 0.x release.

A dataset needs readable text. When the input or output of the failing spans is hashed
(`sha256:...`), dropped or missing, the app redacts content before storage: do not copy those
spans, no eval task can use them. When a tool answers "omitted: mcp_include_content is false",
you cannot see the text, but it may still be stored: ask the developer which it is.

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
   `limit` (20), in example id order. Set `only_changed: false` for every example. One
   call reads at most 995 examples. When the result has `next_after`, the scan stopped
   before the end of the dataset: call again with `after` set to `next_after` to read on
   (the next call can return no rows when no changed example is left). When the result has
   no `next_after`, the scan read the dataset to its end.

Inputs, expected values, outputs, result error texts, and scorer details and error texts
read "omitted: mcp_include_content is false" unless the app sets
`mcp_include_content: true`, because they are built from the content; the scores
themselves are always returned. Starting an experiment
and deleting examples are not tools: the run belongs to the app's process, and examples
are deleted on the dashboard.

## Cost and latency

`usage_summary` with `group_by: "name"` shows the features whose cost or p95 latency a
cheaper model or a shorter prompt should improve. Record those numbers before the change
and compare after it, next to `compare_experiments`.
