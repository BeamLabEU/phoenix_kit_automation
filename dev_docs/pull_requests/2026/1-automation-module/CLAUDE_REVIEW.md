# Code Review: PR #1 — Add the Automation module

**Reviewed:** 2026-12-21
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** 4fe49cd38c7ef9a169a193cda4b897780773d770
**Status:** Merged into `main` together with the fixes below

---

## Summary

The first import of the Automation module: a durable workflow engine on
PostgreSQL and Oban, polling triggers, built-in nodes, a migration chain and
six admin pages. All of `lib/` was read, and the claims in the PR description
were traced to the code.

**Verdict: a sound design; merge with the fixes below.** The fixes are one
commit on top of the PR's head. Each behaviour fix has a test in
`test/phoenix_kit_automation/pr1_review_test.exs`; all 15 fail on the PR's own
code and pass with the fixes.

## Fixed

### BUG - HIGH: "Try failed items again" could wedge a run and stop every trigger
`engine.ex`, `rearm/1`. A failed run's key was marked with the first 8
characters of its UUIDv7. Those are the time, equal for runs made within about
65 seconds. The same item failing twice in that window broke the unique index,
so completing the step raised. The step stayed `running`, and expiring its lease
raised again on every tick. With a deadline set, `expire_deadline` raised too;
it was not isolated, so the tick died before polling and no workflow's trigger
ran again. The mark now uses the UUID's random end, and the deadline pass is
isolated per run. The marked key was also cut to 300 characters, so a long key
could not be taken back; the column holds 400 and the cut is gone.

### BUG - HIGH: a run started by hand never ran while the workflow was off
`engine.ex`, `admit/1`. The list offers Run and the editor offers Run test on a
switched-off workflow, but admission refused everything for status `paused`, so
the run stayed queued. Only runs that start by themselves are held now: from a
trigger, or from another workflow.

### BUG - HIGH: editing a step's input had no effect
`web/run_live.ex`, `start_edit/3`. The edit form was filled with the settings the
old item had already been rendered into. Saving stored them as the override, so
"Save and retry" and "Run from here as a new run" ignored the new input wherever
a setting used `{{ }}`. The form now shows the settings as written.

### BUG - MEDIUM: an empty "For each" could end a run early as succeeded
`engine.ex`, `emit_split/3`. With an empty list, the unused error output was not
settled. A join taking both the Collect and that error output waited forever,
and the run finished as succeeded without the steps below it.

### BUG - MEDIUM: Retry on some failed steps crashed the page
`web/run_live.ex`, `error_text/1`. The refusals `:error_routed` and
`:item_started_again` are atoms that reached `String.downcase/1`. Both now have
a message, and the buttons are hidden for error-routed steps.

### BUG - MEDIUM: Skip and Pass on accepted an error-routed step
`engine.ex`, `skip_step/3`. The other outputs were already settled as "nothing
comes", so "Pass on" passed nothing while recording that it had. Refused now,
as Retry already was.

### BUG - MEDIUM: retrying a run past its deadline lasted under a minute
`engine.ex`, `reopen/1`. The old deadline stayed, so the next tick failed the run
again. A passed deadline now starts over.

### BUG - MEDIUM: a lowered budget did nothing until the next publish
`engine.ex`, `context/1`. Concurrency, deadline, failed-item retry and retention
came from the workflow as it is now, but the budget came from the frozen version,
with no hint in the panel. The budget is now live too. **This changes
behaviour:** it also applies to runs already going.

### BUG - MEDIUM: triggers kept starting runs with the module switched off
`workers/tick.ex`, `workers/poll.ex`. Neither checked `enabled?/0`. They do now;
runs already going carry on.

### BUG - MEDIUM: one bad trigger item stopped polling for other workflows
`triggers.ex`, `poll_all/0`. For example, a key that cannot be text raised out of
the loop. Each workflow is isolated now.

### BUG - MEDIUM: two graphs passed validation but could not finish properly
`graph.ex`. A join fed by a node no trigger reaches waits forever. A disabled
"For each" silently skips everything after it. Both are now reported as problems.

### IMPROVEMENT - HIGH: a ready step whose job was lost waited forever
`engine.ex`, `tick/0`. If a job was discarded, or its node died before claiming
the step, nothing queued the step again. The tick now requeues steps ready for
over 15 minutes, with a unique job so a long queue is not doubled.

### NITPICK, fixed
- A timer that woke erased the settings recorded on its step.
- `mix.exs` packaged a `priv` directory that does not exist.
- Dialyzer and `hex.audit` were missing from `precommit`, unlike the sibling
  modules; its seven warnings are fixed (types and set handling, no behaviour).
- daisyUI 4 classes that do nothing in v5 (`*-bordered`, `tabs-boxed`, `hover`
  on rows) are removed or replaced.
- `.gitignore` named another package's tarball; the README's `phoenix_live_flow`
  link was a relative path; the migration docs did not mention V2.

## Not fixed, for the author to decide

- **IMPROVEMENT - HIGH: secrets in node settings are readable by viewers.** The
  run page masks credential headers, but the editor shows an HTTP node's headers
  in full to anyone with the base `automation` permission. The run page's edit
  form shows them to operators. This needs a decision: mask them for viewers, or
  keep credentials in core's Integrations.
- **IMPROVEMENT - MEDIUM: HTTP requests retry whatever the method.** With three
  attempts, a POST that times out after the server acted is sent again. A 429
  answer, by contrast, is never retried.
- **IMPROVEMENT - MEDIUM: "Run a workflow" has no depth limit.** A workflow that
  starts itself, directly or through another, goes on without end.
- **IMPROVEMENT - MEDIUM: versions and trigger keys are never pruned.** Every
  test run and every re-run saves a whole graph as a new version.
- **IMPROVEMENT - MEDIUM: "Run again from here" on a Merge** in list mode wraps
  the earlier inputs in one more list.
- **NITPICK:** the cost of a step that finishes after its run ended is not
  counted; a node timeout over 30 minutes is cut by the Oban job's own; list
  pages query in `mount`, so they load twice.
- **Before a release:** there is no CHANGELOG, no core-pin conformance test and
  no AGENTS.md, which the sibling modules have.

## Checked and correct

- **Claiming and completing.** Lock order is run, then step. The fence and the
  status check stop a worker that lost its lease from writing.
- **Arrivals.** Unique per connection and occurrence, so a repeated delivery
  changes nothing; nested loops keep separate occurrences.
- **Triggers.** The inbox key and the run commit together. A slow poll cannot
  move a newer cursor back.
- **HTTP guard.** Every redirect is checked again, IPv4 inside IPv6 is unwrapped,
  and credentials do not follow to another origin. DNS rebinding is a stated limit.
- **Permissions.** Every handler that changes something checks `edit` or
  `operate`, and step actions check that the step belongs to the run shown.
