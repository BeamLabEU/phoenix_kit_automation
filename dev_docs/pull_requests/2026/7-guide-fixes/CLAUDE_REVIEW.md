# Code Review: PR #7 — Guide fixes: advanced node settings, clearer workflow pages

**Reviewed:** 2026-12-30
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** baa6053e1440e8d9be4e76d1e4d4e1ec2db09ece

---

## Summary

The whole diff was read, with the code each page's new words describe: which queued
runs the engine holds (`Engine.held?/2`), the hourly pruning, archiving, and how the
node form saves its fields. The `{:split, items, %{dropped: n}}` result is sound: the
Collect after a "For each" counts by `"count"`, which is unchanged.

**Verdict: sound; merge with the fixes below.** They are one commit on top of the PR's
head. The tests are in `test/phoenix_kit_automation/pr7_review_test.exs`.

## Fixed

### BUG - MEDIUM: a crafted settings event ended the editor
`editor_live.ex`, `shorten/1`. The refused value was quoted with `to_string/1`, which
raises for a map or a list of maps. An event's params are client input; before the PR
such a value was read as blank. It is refused like any other now.

### BUG - MEDIUM: Live threads said held runs would start
`live_threads_live.ex`. The note "they start as slots free up. To hold them, switch
their workflow off" was shown whenever a run was queued, also right above runs marked
"Held: the workflow is switched off". It is shown only while some queued run waits for
nothing but a slot. The advice was also wrong for a run started by hand, which starts
even with the workflow off (`Engine.held?/2`); the note says so, and the button's
tooltip no longer promises otherwise.

### BUG - MEDIUM: the Advanced group opened with nothing set
`editor_live.ex`, `set?/2`. A form sends an untouched switch as `false`, so after any
change to a node with an advanced switch that has no default, its group opened every
time the node was selected. `false` with no default counts as not set.

### IMPROVEMENT - MEDIUM: Runs read one version at a time
`runs_live.ex`, `trigger_names/1`. Up to one query per run shown, each with a whole
graph, repeated on every reload while runs move. It is one query now
(`Workflows.version_graphs/1`).

### NITPICK: words beside a setting that were not, or no longer, true
`editor_live.ex`, `workflow_meta`. "Saved as 50" was shown when the save had failed (an
empty name), and a refusal was still there when the panel was opened again, beside the
stored value. A refused field is also left out of the save now, instead of the page's
own copy of it being written back.

### NITPICK: Records counted once
`records_live.ex`. The total came from when the page was opened, so Load older could say
"400 of 401" with 410 there. It is read with the records. Records updated in the same
second also have a fixed order now.

## Not changed

- **Text in a number field can still read as empty.** The browser sends "" for what it
  cannot read as a number, so "-" in Deadline still means none, with no word. Only
  Budget is a text field. Telling the two apart needs a text input or a hook.
- **The Advanced group does not open by itself for a problem found later**, while the
  node stays selected: `JS.ignore_attributes("open")` leaves it to the person. The
  problem is written above the form, and selecting the node again opens the group.
- **`Templates` names modules from a short list**, with a capitalised prefix for any
  other. A new template needing another module may need an entry.

---

## Rechecked on core 3.15.0, 2026-12-31

It uses nothing of core that changed.
See `dev_docs/reviews/2026-12-31-core-3.15.0/CLAUDE_REVIEW.md`.
