# Code Review: PR #3 — Fix the engine's run budget, trigger holds, retries and admission; matching editor and run page fixes

**Reviewed:** 2026-12-27
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** d7386aaf2aeb9075d3fe36ad9f7d587f4ca6ebfe

---

## Summary

The diff of `lib/` was read in full, with `engine.ex`, `workflows.ex` and
`triggers.ex` read whole, and the description's claims traced to the code.

**Verdict: sound; merge with the fixes below.** The fixes are one commit on top
of a merge of `main` into the PR's head. `mix.lock` was the only conflict;
`main`'s was kept (its `leaf` needs the `mdex_native` this PR drops). Unless
noted, each fix has a test in `test/phoenix_kit_automation/pr3_review_test.exs`;
all 8 fail on the PR's own code.

## Fixed

### BUG - HIGH: a branch could be lost and the run still end as succeeded
`engine.ex`, `record_late/4`, `reopen/1`, `expire_running_step/2`. A step still
running when another branch failed the run was stored with `finished_at` set
whatever it returned, and Retry/Skip no longer revives such a step. That is right
for an answer (it is sent on, not paid for twice). But a step that ended in an
error (a timeout, say), a wait for a person, a "For each" split, or whose worker
was lost had nothing to send on, so it stayed cancelled: nothing after it ran, the
run ended `succeeded`, and a cancelled step cannot be retried by hand. Only an
answer sets `finished_at` now; the others run again with the run.

This changes decision A1 of `dev_docs/plans/2026-12-26-design-decisions.md`
("ambiguous results stay stopped"). A call that timed out may have reached its
server, so it can be made twice; the engine's own retries already accept that.

### BUG - MEDIUM: a run started while its workflow was being deleted went with it
`workflows.ex`, `delete/1`. The check for runs was made under the advisory lock,
which inserting a run does not take. A run inserted between the check and the
delete was removed by the cascade. The two paths also took the advisory lock and
the workflow's row in opposite orders, which can deadlock. The check is now made
under the row's `FOR UPDATE` lock, which an insert's foreign key conflicts with.
Found by reading; there is no test, as the shared sandbox connection cannot run
the two at once.

### BUG - MEDIUM: a compressed answer that can't be read became an empty success
`nodes/builtin.ex`, `inflate/2`. A failed inflate gave `""` with status 200. It is
now a failed step, not tried again since the call was made. `deflate` was read
only without its zlib header, the form the HTTP standard does not define, so a
conforming server hit this; both forms are read.

### BUG - MEDIUM: a hidden required setting stopped a workflow being switched on
`graph.ex`, `missing?/2`. A required field hidden by `show_if` and without a
default was still asked for, though the editor does not show it. The opposite
also happened: whether a field is shown was decided from stored values alone, so
one shown because of another field's default could be empty unnoticed.

### IMPROVEMENT - MEDIUM: the page did not say how a workflow with runs can be deleted
`web/workflows_live.ex`, `web/editor_live.ex`. The refusal spoke of the runs' "keep
time", but runs are now kept for ever by default, and the setting's help said
"until you delete it", which no page offers. The refusal now names the setting.

### NITPICK
- `run_save_record/3` cut the key at 300 graphemes; the column counts code points,
  so a key with combining characters raised. It uses `Engine.clip/2` now.
- Decision A7 still said waiting runs hold their slot, which the PR's last round
  reversed. Marked superseded.

## Not changed

- **NITPICK:** `merge_input/1` tells a re-run Merge by its input's shape. A Merge with
  a single source that is itself a Merge is flattened too. That graph does nothing
  useful, so a marker on the re-run is not worth it.
- **"Runs at once" set to 1 no longer means strictly one at a time** for a workflow
  with "Ask a person": an answered run goes on beside the one admitted meanwhile.
  Decided and documented in the PR; worth a line in the release notes.
- **The budget fix needs phoenix_kit_ai PR #71**, as the description says. Release the
  two together.

## Checks

166 tests, 0 failures. Compile with warnings as errors, format, `credo --strict`,
dialyzer and `deps.unlock --check-unused` pass. `hex.audit` fails on `main`'s own
lock, not on this PR: `phoenix_kit` 3.14.0 is retired in favour of 3.14.1.

---

## Rechecked on core 3.15.0, 2026-12-31

Its core calls are unchanged. The manifest (`expected_schema.ex`) was regenerated.
See `dev_docs/reviews/2026-12-31-core-3.15.0/CLAUDE_REVIEW.md`.
