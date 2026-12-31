# Code Review: PR #8 — Read the migration version through core's ModuleChain

**Reviewed:** 2026-12-31
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** c1342105750d18aaecdac17c6667490480ed714b
**Status:** Open. Not to be merged before the core release with phoenix_kit #1162

---

## Summary

`PhoenixKitAutomation.Migrations` drops its own marker reader for core's
`PhoenixKit.Migrations.ModuleChain`. The old one ended in `rescue _ -> 0`, and
0 means "not installed", which `mix phoenix_kit.update` answers with a
migration from V1 whose rollback drops the tables. The new one raises.

**Verdict: correct; blocked on a core release.** No defect found in the code.

## Checked

- **The marker is the same.** `version_comment/3` writes the statement the
  module wrote (`Helpers.qualify_table/2`, a bare number), and
  `unmarked_version: 1` keeps "a table without a marker is version 1".
- **The prefix is resolved once.** `up/1` and `down/1` put the validated prefix
  back into `opts`, so the reader, the steps and the marker use the same one.
  What is now refused (capitals, spaces), core's own install refuses too.
- **Everyone who calls it copes with a raise.** `Migrations.Modules.describe/2`
  reports it and writes no migration; `Repair.module_version_state/2` answers
  `:unknown`. Nothing in this module calls `migrated_version_runtime/1`.
- **The two differences the PR names** (`'2 '` and `'0'` now read 1) cannot meet
  an install: the chain has only ever written a bare number of 1 or more.

## Open, for the merge

### BUG - HIGH (if merged now): the floor has no `ModuleChain`
Core 3.14.1, the newest on Hex and the floor in `mix.exs`, does not have the
module. Merged today, `mix precommit` fails on `main` and a host on 3.14.1
cannot migrate. The PR says so itself. In the change that merges it:

1. raise the floor in `mix.exs`, `README.md`, `AGENTS.md`, `CHANGELOG.md` and
   the conformance test, then `PHOENIX_KIT_FLOOR=1 mix deps.get`;
2. take `@moduletag :needs_unreleased_core` out of
   `migrations_version_test.exs` and the `exclude` out of `test_helper.exs`.
   Left in, the ten version tests never run by default.

### NITPICK: `@moduletag :integration` selects nothing
No other test here carries it, and there is no unit-only mode. It can go with
the other tag.

## Validation

Against core `main` (bac482e70), with `--include needs_unreleased_core`:
362 tests, 0 failures.
Merged with #9 and the fixes on `main`, `mix precommit` passes too.

---

## Follow-up, 2026-12-31: core 3.15.0

The PR was closed and its commit folded into #9 unchanged. What is left of this
review is in the second section of `../9-core-components/CLAUDE_REVIEW.md`.
