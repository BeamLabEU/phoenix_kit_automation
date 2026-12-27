# Release Review: 0.1.0 (second reviewer)

**Reviewed:** 2026-12-27
**Reviewer:** Mistral Vibe (Mistral Large)
**Scope:** all of `lib/` and `test/` at `640387b`, the first reviewer's release
commit. Three read-only review passes ran in parallel over the web layer, the
nodes/triggers layer and the core modules; every finding below was re-verified
against the code (and, where behavior was in question, empirically on OTP 28.5)
before it was fixed or dismissed. The first reviewer's fixes were checked and
not re-reported.

## Summary

**Verdict: agree with the first reviewer — ready to publish once the fixes
below are in.** The engine's locking, fencing, arrivals and cursor handling
hold up under a second read. This round found two bugs that could lose or
misroute work silently, one that crashed a person's retry, and a set of
smaller problems; all are fixed in the commit that adds this file, each with a
test in `test/phoenix_kit_automation/mistral_review_test.exs` that fails on
`640387b` (verified by mutation: reverting each fix fails its test).

## Fixed

### BUG - HIGH: an item key starting with `failed:` crashed a person's retry, or handed the run another item's key
`engine.ex`, `reclaim_key/1`. Any `dedupe_key` beginning with `failed:` was
taken for a freed item's mark and split on the first colon. An item whose own
key is `failed:x` (provider keys are namespaced with colons) with "Try failed
items again" off — the default — raised `MatchError` inside the retry
transaction, crashing the LiveView event. A key `failed:a:b` was silently
re-split: the run's key was rewritten to `b` and an inbox row for `b` inserted,
blocking an unrelated item. Only the mark's exact shape (`failed:` + the run's
last 12 hex characters + `:` + the key) is now taken back; anything else is
left alone.

### BUG - MEDIUM: a "Save record" collection over 100 characters failed every run
`nodes/builtin.ex`, `run_save_record/3`. The key was fitted to its `varchar(300)`
column; the collection was not fitted to its `varchar(100)`. A long collection —
typed, or filled in from the item by a template — saved and activated fine, then
raised `Postgrex 22001` on every run, surfacing as a raw database banner. The
collection is now fitted like the key (`Engine.fit_key/2`, hash-suffixed), so two
long collections that start alike stay two collections.

### BUG - MEDIUM: an unfilled rule row was saved and sent every item out of the wrong port
`web/fields.ex`, `web/editor_live.ex`, `condition.ex`, `graph.ex`. "+ Rule"
appends a blank row and saves the draft at once; the form cast kept blank rows;
and a rule with an empty path read as *the whole item*, so under "all" one
blank row sent every item out of `false` (with `ne`/`exists`, out of `true`).
Strict validation did not look at rules. Now: the cast drops rows with no
field, `Condition.match?/3` skips them (a non-list rules value reads as false
instead of crashing), and `Graph.validate(strict: true)` flags them ("Rules row
1 has no field") so activation refuses a draft that still holds one — the
editor shows it as a problem to fix.

### BUG - MEDIUM: a gzip answer cut at the byte budget could spin or misreport, depending on OTP
`nodes/builtin.ex`, `inflate_loop/4`. The loop had no "no progress" exit and
matched zlib's answers as `{state, chunk}` only. On OTP 28.5 (tested
empirically) a truncated stream terminates — `safeInflate` there answers
`:finished` when the input is exhausted — so the answer was the first megabyte,
as designed. On older OTPs (Elixir 1.18 supports OTP 25+), an exhausted stream
answers `{:continue, ""}` forever — the loop spun until the 60 s node timeout,
failed the step as `:timeout` and retried it three times — or an error tuple was
bound as `chunk` and raised. The loop now exits on no progress (returning what
inflated, `finished? = false`), handles error/need-dictionary tuples explicitly,
and treats "nothing inflated at all" as unreadable rather than an empty answer.
Behavior on OTP 28.5 is unchanged (pinned by a test); the fix is for the older
OTPs hosts may run.

### IMPROVEMENT - MEDIUM: the run page masked credentials from everyone, editors included
`web/run_live.ex`. The README's policy is "masked for people who may only look;
editors see them, and operators do when they edit a step". The editor applies
it (`edit?`), but the run page redacted unconditionally — an owner debugging a
failed HTTP step saw `••••` where the editor showed the value. The run page now
gates redaction on `edit?` like the editor: canvas and the settings blocks show
raw values to editors, masked to everyone else. The step edit form's pre-fill
is deliberately unchanged: operators see stored settings *when they edit a
step*, as the README and the `operate` permission describe. (A first-pass
finding claimed that form was a leak to operate-only users; checked against the
documented policy, it is the intended behavior, not a bug.)

### IMPROVEMENT - MEDIUM: `as`, `field` and `pick` ignored resolved settings
`engine.ex`, `emit_split/4`, `check_collect/3`, `collected/3`. Every other
setting reaches the node resolved (templates filled, a person's override
merged); these three were re-read raw from the graph. An operator's
"edit settings" override of a For each's `as` was stored and displayed but had
no effect, and a template in a Collect's `field` was never filled. `as` now
comes from the step's resolved settings; a Collect's `field`/`pick` are resolved
against the item the loop started with (no Collect step exists yet, so no
per-step override is possible there — noted on the function).

### IMPROVEMENT - MEDIUM: junk event params crashed pages; the editor had no catch-all
`web/editor_live.ex`, `web/run_live.ex`, `web/runs_live.ex`,
`web/live_threads_live.ex`, `web/workflows_live.ex`, `web/records_live.ex`,
`editing.ex`. The project's own bar is "junk from the browser or the URL does
not crash a page", but `flow:move`/`flow:delete`/`flow:select` with non-list
params, `rule_remove` with a non-binary index, `node_settings` with a non-map
`s`, `test_input`/`pick_sample`/`when_change`/`palette_search` with maps,
`node_duplicate` on a deleted node, `breakpoint` with a map, `save_edit`
without its keys, and any unknown event name in the editor (no catch-all
existed) all raised `FunctionClauseError` and killed the LiveView.
`rule_add`/`rule_remove` also accepted any field name, which could write rule
rows over a real setting (the URL, say). Now: shape guards on those handlers, a
catch-all `handle_event` on all six LiveViews, `Editing.move/2` and
`delete/3` tolerant of junk, and rule events validated against the selected
node's spec.

### IMPROVEMENT - MEDIUM: a switched-off module's nodes were still offered
`registry.ex`, `web/editor_live.ex`. The registry's moduledoc promised nodes of
a switched-off module stay known but are marked unavailable for the palette;
nothing implemented it — the AI module switched off, its nodes still appeared
in the palette and could be added. Now `Registry.available?/1` refuses them
(built on `ModuleRegistry.enabled_modules/0`), the palette leaves them out, and
adding one flashes why. They stay known to the registry, so runs in flight —
and later runs of graphs that already hold them — keep working; activation is
deliberately unchanged (blocking it would break runs in flight, since execution
reads the same registry).

### NITPICKs fixed
- `engine.ex`: a retried wait kept its old `wake_at` (and its old scheduled job
  could release the step before the retry backoff); `complete/2` raised if the
  run or step row was deleted while the node ran (defensive — retention cannot
  reach it today: `keep_days` ≥ 1 against a step's ≤ 30 min life); `version_for`
  and `rerun_from` accepted another workflow's version, running its graph with
  this workflow's settings; `max_concurrency`/`max_waiting` honored any positive
  integer (capped at 100 at read time, like the deadline and retention days);
  a redundant `parent_keys -- []` in `collected/3`.
- `nodes/builtin.ex`: a Wait of a huge or non-numeric `minutes` overflowed the
  date arithmetic (capped at ten years, the deadline's cap; non-numbers wait
  the default); `origin/1` treated an explicit default port as another origin,
  dropping credentials on a same-site redirect (normalized to the scheme's
  default — note `URI.to_string` already drops default ports, so the live case
  is the typed address carrying the port).
- `triggers.ex`: `wake_topics/0` subscribed disabled and poll-less triggers,
  queuing polls that did nothing; now the same filter `poll/2` applies.
- `workflows.ex`: `deactivate/2` wrote a "deactivated" audit event even when the
  update failed; `prune_runs` doc said "done" for the `succeeded` status;
  `get!/1` skipped the UUID cast `get/1` has.
- `editing.ex`: `connect_refusal` returned the atom `:no_such_node` among
  sentence messages (flashed raw); `delete/3` raised `KeyError` on a partial
  graph where its siblings tolerate one.
- `migrations.ex`: `step(2, :down)` dropped the index but left the widened
  columns while `down/1` recorded version 1 — the marker misdescribed the
  schema; down now reverses the alters (failing loudly if a value no longer
  fits, rather than leaving a lying marker), and the missing `statements(2,)`
  clause is added.
- `web/redact.ex`: the key/value pair clause matched any map holding `"key"`
  and `"value"`, swallowing sibling keys unmasked; restricted to exactly those
  two keys.
- `web/editor_live.ex`: `int/2` accepted trailing junk (`"4.5"` → 4); the
  "when it runs" dialog switched the workflow on even when the timing change
  failed to save (now activates only after a successful save); refreshing
  samples overwrote a picked item with item 0 (the comment contradicted the
  code; the pick now stays).
- `url_guard.ex`: the comment claimed IPv4-compatible `::a.b.c.d` addresses are
  judged by the embedded IPv4; they are refused (fail-closed) — comment corrected.

## Not changed (with reasons)

- **IMPROVEMENT - MEDIUM (first reviewer's, still open): credentials are stored
  as plain text.** The lasting answer is core's Integrations; documented in the
  README. This round's redaction work narrows who sees them, not how they are
  stored.
- **Module disable gates trigger polling, not admission.** With the module
  switched off under Settings → Modules, `Engine.tick` still admits queued runs
  of active workflows (runs in flight carry on, as documented — but queued ones
  start too). Whether "off" should hold those as well is a policy call; left for
  the owner.
- **NITPICK: the spring-forward catch-up window** (`cron.ex`, `slots_between`)
  iterates naive minutes, so inside the 15-minute window a cron naming a wall
  minute that never existed (02:30 on jump day) fires late with a fabricated
  slot. This refines the accepted DST limit; fixing it needs a wall-clock
  round-trip check per minute.
- **NITPICK: `take_saved`'s guarantee is incomplete** — a settings form
  debounced in the browser still applies its full node settings after another
  tab's save arrived. Inherent to last-write-wins; a per-node graph hash in the
  form would close it.
- **NITPICK: `Condition` string operators with an empty right side**
  (`contains`/`starts_with`/`ends_with` with a missing value match everything,
  since the text of nil is ""). Semantics choice, left as is.
- **NITPICK: `Engine.normalize/3`'s triple contract is ambiguous** —
  `{:ok, value, %{cost: …}}` reads as metadata while `{:ok, "port", %{…}}`
  reads as port+value; a result map with atom `:cost`/`:port` keys on a named
  port would be misread. No builtin node returns that shape; documented here so
  host nodes avoid it.
- **NITPICK: test-only deprecation warnings** — the HTTP tests set Req's
  `adapter` to a function, deprecated in req 0.7.5 in favour of a module. Test
  noise only; rewriting the adapter pattern across the test files is its own
  change.
- **The run budget still needs a newer `phoenix_kit_ai`, and both templates
  still need `phoenix_kit_instagram`** (not on Hex) — unchanged from the first
  review.

## Release preparation

CHANGELOG entries for this round's fixes are in the "For those who installed it
from git" section, next to the first round's. The gate is green:
`mix precommit` (compile `--warnings-as-errors`, `deps.unlock --check-unused`,
`hex.audit`, `format --check-formatted`, `credo --strict`, `dialyzer`) and
`mix test` — 196 tests, 0 failures (178 at `640387b` + 18 new).
