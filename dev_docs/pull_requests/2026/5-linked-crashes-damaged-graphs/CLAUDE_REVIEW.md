# Code Review: PR #5 — Fix linked crashes, damaged graphs and field names leaking item contents into job errors

**Reviewed:** 2026-12-29
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** fc4b1940fa899927d09fea5b192f2acab376975c

---

## Summary

The diff of `lib/` was read in full, with the parts of `engine.ex`, `triggers.ex`,
`workflows.ex` and the pages around it, and the description's claims traced to the
code.

**Verdict: sound; merge with the one fix below.** It is a commit on top of a merge of
the PR into `main` (no conflicts). Its tests are in
`test/phoenix_kit_automation/pr5_review_test.exs`.

## Fixed

### NITPICK: the editor said a draft was "changed elsewhere" when it was not
`web/editor_live.ex`, `take_saved/2`. The page fills in a damaged or an empty draft
when it opens, but compared what is stored, not filled in, with what it shows. Any
news of the workflow (a rename, switching off) then said "This workflow was changed
elsewhere", and dropped the undo history. For a draft stored as JSON `null` the two
could never be equal, so it came back every time. An empty draft (`{}`) had the same
fault before the PR. Both sides are filled in now. Three of the four tests fail on
the PR's code; the fourth guards that a real change is still announced.

## Not changed

- **An answer that comes over a damaged graph is lost, with its cost.** When the
  version is damaged while a node runs, `over_graph/2` replaces its answer with the
  failure, and `record_late/4` finds no node kind and stores neither answer nor
  `finished_at`. After a repair, a retry calls the node again (an HTTP POST, a paid AI
  call), and the first cost is missing from the run's. It takes a hand edit in the
  seconds a node runs, and the module promises no exactly-once.
- **Only a value that is no object is damaged.** An object whose `nodes` is no list
  still reads as a graph without nodes, so approving a step over it can still end the
  run as succeeded. It leaks nothing. An empty graph must stay valid, so telling the
  two apart needs a rule of its own.
- **`Workflows.update/2` drops a `graph:` without a word** and answers `{:ok, wf}`.
  It is documented and nothing in this package passes one, but host code that did will
  seem to save. Worth a line in the release notes, beside the one the description
  asks for about #4.
- **The editor reads the whole running version again on every save** (`check_running/1`),
  to show one badge. One read by primary key; fine at the sizes seen.
- **`FOR UPDATE` in `save_graph/2`** could be `FOR NO KEY UPDATE`, as the author's own
  review says. The lock is short, and the rest of the module uses `FOR UPDATE`.

## Checked and holds

- `Isolate`: the answer is sent before the process between ends, so it is always read
  first; a caller killed, cancelled or over Oban's time takes the task with it, one
  that traps exits included; an answer that comes as the time runs out still counts.
- Only the class of an exit reaches the step, the log line and the page
  (`Crash.exit_class/1`), an Erlang `{:badkey, key, map}` included.
- No poll or node is called inside a transaction, so running a poll in another process
  takes it out of none.
- A damaged version starts no run, fails a queued or running one, refuses the actions
  that go through `step_action/4` before anything is written, and can be cancelled.
- `save_graph/2` keeps its answers for a deleted workflow, and announces the change
  after its transaction.
- Not looked at in a browser.

## Checks

323 tests, 0 failures. Compile with warnings as errors, unused deps, `hex.audit`,
format, `credo --strict`, dialyzer and docs pass (Elixir 1.19.6, OTP 28.5). The two
dialyzer warnings the description reports with Elixir 1.18.4 do not appear here.

---

## Rechecked on core 3.15.0, 2026-12-31

It uses nothing of core that changed.
See `dev_docs/reviews/2026-12-31-core-3.15.0/CLAUDE_REVIEW.md`.
