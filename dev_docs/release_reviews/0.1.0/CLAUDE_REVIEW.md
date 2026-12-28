# Release Review: 0.1.0

**Reviewed:** 2026-12-27
**Reviewer:** Claude (claude-opus-5-6)
**Scope:** all of `lib/` at `62e499a`, plus the uncommitted core 3.14.1 pin. The
package has never been on Hex, so everything is new since the last release.

## Summary

**Verdict: ready to publish once a second reviewer agrees.** The engine's locking,
fencing, arrivals and trigger cursors hold up. One bug could lose work silently; it
and the smaller problems below are fixed in the commit that adds this file. Unless
noted, each has a test in
`test/phoenix_kit_automation/release_0_1_0_review_test.exs` that fails on `62e499a`.

## Fixed

### BUG - HIGH: a retried step could lose its branch and the run still succeed
`engine.ex`, `retry_step/3`. A failed step kept its `finished_at` when retried. If
another branch failed the run before it ran again, `reopen/1` took it for a step that
had answered late: it was not run again, nothing below it ran, and the run ended
`succeeded`. This is the case PR #3's review fixed for late errors, reached another way.

### BUG - MEDIUM: two long keys that start alike were one key
`triggers.ex`, `nodes/builtin.ex`. Keys were cut at 300 characters. A second item whose
key differed only after that never started, and a second record replaced the first. A
longer key now ends in a hash of the whole (`Engine.fit_key/1`).

### BUG - MEDIUM: an item's text was read as a template in If and Filter
`nodes/builtin.ex`, `condition.ex`. A rule's value was filled in twice, so an item whose
text held `{{ … }}` was compared with another field's value and could take the wrong
branch.

### BUG - MEDIUM: an out-of-range setting broke more than its own workflow
`engine.ex`, `workflows.ex`, `web/editor_live.ex`. A huge "Keep finished runs for" raised
inside `prune_runs/1`, whose caller swallows errors, so no workflow's old runs were
deleted. A huge deadline refused every run of the workflow. A budget of `NaN` raised when
a step completed, leaving it running. The first two are capped; the third is no budget.

### IMPROVEMENT - HIGH: people who may only look saw credentials
`web/redact.ex`, `web/editor_live.ex`, `web/run_live.ex`. Left open by PR #1's review.
The editor showed an HTTP node's headers and address in full to anyone with
`automation`. They are masked there now, and on both canvases. The run page's masking
moved to `Web.Redact`; it also covers query parameters and field lists, and no longer
masks a "Save record" node's key.

### IMPROVEMENT - MEDIUM: a due wait was queued again on every tick
`engine.ex`, `tick/0`. With a long queue, each due wait gained a job a minute.

### IMPROVEMENT - MEDIUM: a rule's field written as `{{ field }}` never matched
`condition.ex`. Every other setting takes that form, so it is an easy mistake.

### NITPICK
- An expired lease was not broadcast, so an open run page kept showing the step as
  running (no test).
- "Set fields" could write `a.b` but not remove it, and its help offered renaming, which
  it does not do.
- A negative "At most" on "For each" took elements from the end of the list (no test).
- A decision's note is cleaned like other text before it is stored (no test).
- Docs: `Schemas.Workflow` listed settings that do not exist; the README said runs are
  deleted after 30 days by default, which is no longer so.

## Release preparation

CHANGELOG, HexDocs setup, the changelog in the package, a core-pin conformance test, and
README sections on installing from Hex and on security.

## Not changed

- **IMPROVEMENT - HIGH: credentials are stored as plain text** in graphs, versions and
  steps, and operators see them when editing a step. The lasting answer is core's
  Integrations. Documented in the README.
- **IMPROVEMENT - MEDIUM: HTTP retries whatever the method** (decided earlier). Documented.
- **The run budget needs a newer `phoenix_kit_ai`.** Its PR #71 is merged, but Hex still
  has 0.33.0. Publish that package first, or together with this one.
- **Both templates need `phoenix_kit_instagram`, which is not on Hex.** Without it they
  are listed as unavailable.
- **NITPICK: daylight saving.** A schedule set inside the hour that is skipped in spring
  does not run that day.
- **NITPICK: list pages query in `mount`**, so they load twice.
- **NITPICK: the pages are in English only.**

## Second pass, 2026-12-28: the fixes of `6d1870e`

Read the second reviewer's diff against the code. Its two bugs of lost or crashed work
(the `failed:` key, the long collection) are real and fixed. Four of its changes needed
correcting; each has a test in `test/phoenix_kit_automation/followup_review_test.exs` that
fails on `6d1870e`.

### BUG - MEDIUM: an unfinished rule row vanished while it was being filled in
`web/fields.ex`. Rows without a field were dropped when the form was read, and the form is
read on every change: picking the operator first, or clearing the field to retype it, took
the row away. It is kept now. The run-time skip and the check before switching on, both from
the same commit, are what protect a run.

### IMPROVEMENT - MEDIUM: "Hold the queue" above 100 held it at 100
`engine.ex`. The cap put on `max_waiting` stopped admission earlier than the person had set,
with the page still showing their number. A large value is harmless there, so it is not capped.
"Runs at once" keeps its cap of 100, and the editor now saves no more than that.

### NITPICK
- A key shaped like another run's mark (`failed:` and twelve hex characters) was still split.
  The mark is compared with the run's own now.
- Fetching samples again kept the mark on the picked position, which may hold another item.

### Brought over from the sibling modules
A full `AGENTS.md` (with `CLAUDE.md` linked to it), `Paths`, the `expected_schema/0` manifest,
docs in the `precommit` gate, `test.setup` / `test.reset`, core locked at its floor, a database
preflight, tests for the shared conventions, and README sections on requirements, writing a
node, troubleshooting, removal and development. Not brought over: translations and core's
Activity log. Both are listed under "Open points" in `AGENTS.md`.

The fixes are in the commit that adds this section.
