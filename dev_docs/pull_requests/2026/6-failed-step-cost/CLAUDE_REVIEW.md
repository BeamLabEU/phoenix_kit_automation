# Code Review: PR #6 — Count a failed step's cost in the step and the run

**Reviewed:** 2026-12-29
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** 2b81c581030b7678300aa2bcc8adea24192c0166

---

## Summary

The whole diff was read, with the engine's claim, completion, late answer, failure,
budget, lease and retry code around it, and the AI nodes' side of the contract
(`automation_nodes.ex` in BeamLabEU/phoenix_kit_ai#75, still open). The two agree: the
AI nodes send a cost only when `ctx.error_cost` is `true` and the cost is above zero.
The totals add up on every path: a live failure, a late one, and a success after
failed attempts.

**Verdict: sound; merge with the fixes below.** They are one commit on top of the PR's
head. The tests are in `test/phoenix_kit_automation/pr6_review_test.exs`.

## Fixed

### BUG - MEDIUM: a billed failure over the budget was tried again
`engine.ex`, `fail/5`. The PR is the first to let a failed attempt cost something, but
the retry branch returned without looking at the budget. With a budget of $0.50 and
attempts at $0.75, all three were made and paid for, and the run then ended with the
node's error, not the budget's. The README says the budget is checked after each
step's cost. Now a step whose run is over its budget is not tried again. The step
fails with its own reason, so a person can still retry it, and the run fails with the
budget's. A wired `error` output is still followed first, and the run stops there.

### BUG - MEDIUM: a cost of NaN or Infinity left the step stuck
`engine.ex`, `normalize/2`. "A cost that is not a number" was meant to be a bad
return, but `Decimal` has values for both. Ecto refuses to store them, so completing
the step raised and rolled back. The step stayed `running` until its lease expired and
was then run, and paid for, again. It is a bad return now. A success carrying such a
cost had the same fault before the PR; it now completes and counts nothing, as it
already did for a cost that could not be read.

### IMPROVEMENT - MEDIUM: an unknown cost made a passing failure final
`engine.ex`, `normalize/2`. A success may carry `cost: nil`, but
`{:error, reason, %{cost: nil}}` was a bad return: never retried, and its reason lost.
A node that passes on whatever cost it was given would meet this whenever the price is
not known. It is a plain `{:error, reason}` now. The AI nodes never send nil.

### NITPICK: the advice on reasons moved to the wrong return shape
`node.ex`. The new list item was put in the middle of the `{:error, reason}` one, so
"give the reason as a string" read as being about failures with a cost only. It is
back where it was.

## Not changed

- **A map with anything beside `:cost` is a fatal bad return**, and its cost is not
  counted. The author chose this and tests it; it matches how other unknown shapes are
  treated.
- **A billed failure over a damaged graph is lost with its cost**, as a success is. The
  PR #5 review records why that is left.
- **A negative cost is accepted**, from a success as before and now from a failure. It
  would lower the run's total. No node sends one.

---

## Rechecked on core 3.15.0, 2026-12-31

It uses nothing of core that changed.
See `dev_docs/reviews/2026-12-31-core-3.15.0/CLAUDE_REVIEW.md`.
