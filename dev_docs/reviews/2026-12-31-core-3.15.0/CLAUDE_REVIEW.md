# Code Review: the merged PRs (#3 to #7) on core 3.15.0

**Reviewed:** 2026-12-31
**Reviewer:** Claude (claude-opus-5-6)
**Scope:** `main` at b091ad0, which requires core `>= 3.15.0`. What core changed
between 3.14.1 and 3.15.0, against what this module uses of it. Each PR's own
code was reviewed when it was merged; this does not repeat that.

---

**Verdict: nothing in #3 to #7 breaks on 3.15.0.** Core's changelog led to one
bug of ours, older than those PRs, and one simplification. Both are in the
commit that adds this file.

## Fixed

### BUG - HIGH: on an older Oban schema the `Tick` cron never ran, and took the others with it
`workers/tick.ex`, there since the first import (#1). `unique: [period: 50]` left
the states to Oban, whose defaults include `suspended` from 2.23.1 on. An Oban
schema older than version 14 does not have that state, so the insert raises
`invalid input value for enum oban_job_state: "suspended"`.

- Nothing polls, no Wait ends, no lease or deadline expires.
- Cron inserts a minute's jobs in one transaction, so the host's and core's other
  jobs of that minute are rolled back too (`PhoenixKit.ObanSchema` says so).

A host is there when its Oban was updated and its schema was not. Oban 2.24.3
refuses to start on such a schema unless it is marked `∞`; our `~> 2.20` also
admits versions before that. Reproduced on such a schema: `Tick` raised, `Poll`
and the engine's `enqueue_once/1`, which name their states, went in.

`Tick` now names Oban's defaults less `suspended`, as core's workers do in
3.15.0. `conventions_test.exs` checks every unique worker; it failed on `Tick`
before the fix. The rule is in `AGENTS.md`.

### IMPROVEMENT - MEDIUM: the manifest leaves its plumbing to core
`expected_schema.ex`, regenerated with 3.15.0's generator. Its objects and
`chain_hash/0` are the same; about 60 lines of private functions are now
`PhoenixKit.Migrations.ExpectedSchema.Object`'s. The generator spells that module
out on purpose, which `credo --strict` refuses, so a new `.credo.exs` exempts
this one file from `AliasUsage`. Everything else is credo's defaults.

## Checked, nothing to do

- **Unchanged in core:** `PubSubHelper`, `Settings`, `RepoHelper`, `TimeZone`,
  `Routes`, `Json`, `ModuleRegistry`, `SchemaPrefix`, `Dashboard.Tab`,
  `Auth.Scope`, `Actor`, `URLSigner`, `icon`, `modal`, `button`, `empty_state`.
- **`table_default`, `nav_tabs`:** new options only.
- **Settings saved again on reconnect** (core fixed this in its own forms). The
  editor's two saving forms are in a panel, and a fresh mount has none open, so
  LiveView has no form to send again.
- **Inline tags under a Content-Security-Policy:** core has a test helper now;
  `conventions_test.exs` already allows no inline tag at all.

| PR | What it uses of core | On 3.15.0 |
|---|---|---|
| #3 engine budget, holds, admission | `Routes`, `ModuleRegistry`, `Json`, `button`, `link`, the manifest | the manifest regenerated |
| #4 readable errors | nothing new | no change |
| #5 linked crashes, damaged graphs | nothing new | no change |
| #6 a failed step's cost | nothing new | no change |
| #7 guide fixes | `icon` | no change |

## Open when this was written, fixed by the merge of #9

### BUG - HIGH: a failed read of the migration version counts as "not installed"
`migrations.ex`, `migrated_version_runtime/1` ends in `rescue _ -> 0`, and
`mix phoenix_kit.update` answers 0 with a migration whose rollback drops the
tables. #9 fixes it with core's `ModuleChain` and is ready to merge, so it is
not fixed a second time here.

## Validation

Core 3.15.0 from Hex: 357 tests, 0 failures; `mix precommit` passes. With #9
merged on top: 367 tests, 0 failures, and `mix precommit` passes too.
