# Code Review: PR #9 — Use core components in place of hand-built ones

**Reviewed:** 2026-12-31
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Max Don (mdon)
**Head SHA:** 81e979eb6982cddaa08f87913861e4f0daa47915
**Status:** Open. Not to be merged before the core release with phoenix_kit #1161 and #1164

---

## Summary

Selects, the run page's tabs, both status badges, `ago/1`, `at_text/2` and
`clock/2` go through core. Names, events and values are the same.

**Verdict: a good swap; blocked on a core release.** It brought two crashes,
whose cause is fixed on `main` in lines the PR does not touch, so the PR merges
without conflicts and needs no change for them.

## Fixed (on `main`, in the commit that adds this file)

Tests: `test/phoenix_kit_automation/pr9_review_test.exs`.

### BUG - MEDIUM: a crafted filter address or schedule value ends the page
`runs_live.ex`, `editor_live.ex`. The old markup compared (`@params["status"] ==
s`), which is false for a map. Core's `<.select>` gives the value to
`options_for_select/2`, which escapes it, and `Phoenix.HTML.Safe` raises on a
map. With the PR, `/runs?status[x]=1` answers 500, and a `when_change` with
`w[freq][x]` ends the editor. Neither happens on `main`.

Both now keep only text where the params are read: `filters/1` (used by the
address and by the form) and `take_when/1`. The latter also covers `w[time]`,
which goes into a text input.

### BUG - MEDIUM (already on `main`): a map stored as a choice made a workflow impossible to open
`display.ex`, `fields.ex`. A graph can be stored by code. With a map in a
`:select` setting, `Display.setting_text/3` called `to_string/1` on it while
drawing the canvas, and the setting's own input did the same. The canvas now
leaves it out and the input shows nothing picked. The schedule dialog's "What's
already there" had the same `to_string/1`; it now reads anything but `"all"` as
`"new"`, as the PR's select does.

## Open, for the merge

### BUG - HIGH (if merged now): the floor has none of this
Core 3.14.1, the newest on Hex, has no `Date.for_viewer/3`, no `loading` on
`status_badge` and no `size` on `nav_tabs`. The description says that the pin
stays at `>= 3.14.1`. It cannot: a host on 3.14.1 would get an undefined
function on the run page. Our rule is to raise the floor in the same change
(`mix.exs`, `README.md`, `AGENTS.md`, `CHANGELOG.md`, the conformance test, then
`PHOENIX_KIT_FLOOR=1 mix deps.get`). #8 waits for the same release.

### IMPROVEMENT - MEDIUM: two languages in one sentence
The pages are English, with no Gettext backend. `Date.ago/1` and month names
follow the viewer's locale, so an Estonian or Russian viewer reads "started"
followed by a translated time. Not changed: core's parts of these pages are
translated already, and the answer is this module's own catalogue (an open point
in `AGENTS.md`).

### NITPICK: past a week, `ago/1` shows the date in UTC
`at_text/2` beside it uses the viewer's zone, so near midnight the two can be a
day apart. It is core's `Date.ago/1`, which takes no viewer; to be fixed there.

## Checked

- **Tabs:** `nav_tabs` sends `phx-value-tab`, which `handle_event("tab", …)` reads.
- **Badges:** every colour is passed, so core's own status colours (`draft` is a
  warning there) do not show through.
- **Settings select:** the "—" still shows when the field is optional or empty.
- **Times:** seconds are kept in both of the site's time formats, and a
  `NaiveDateTime` is still read as UTC.

## Validation

Against core `main` (bac482e70): the PR's 352 tests pass. With #8, #9 and the
fixes merged together: 366 tests, 0 failures, no conflicts.
`mix precommit` passes on that merge too.
`main` with the fixes, on the locked core 3.14.1: 356 tests, 0 failures, and
`mix precommit` passes.

---

## Second review, 2026-12-31: with #8 folded in, on core 3.15.0

**Head SHA:** 02341dffe03f72b09ec87aeccb5e70cb4129a3af

**Verdict: ready to merge**, with the one change below.

The PR now also carries #8 and a dependency update. The code of both is what was
reviewed before; only `mix.lock` is new.

- **The floor (BUG - HIGH above) is resolved on `main`.** Core 3.15.0 is on Hex
  with everything the PR uses, and `main` requires `>= 3.15.0 and < 4.0.0`. The
  description's "the pin stays `>= 3.14.1`" is out of date.
- **What core changed after the first review** in `ModuleChain` and `Date` does
  not reach this module: a list that is no keyword list is refused as a prefix,
  `guarded_constraint/4` (not used here), a translated AM/PM.
- **`phoenix_live_flow` 0.2.0** changes only the encoder, `Jason` to `JSON`; its
  JS is the same. Nothing given to the canvas is a struct or a `Decimal`.
- **`bcrypt_elixir` 4** is no longer held back: core 3.15.0 accepts it. `main`'s
  lock has it, without `comeonin`, which it does not need.

### To do in the merge
Take `@moduletag :needs_unreleased_core` (and the unused `:integration`) out of
`migrations_version_test.exs`, and the `exclude` out of `test_helper.exs`. Left
in, the ten version tests never run by default.

The mixed languages and `ago/1`'s UTC date stay as noted above.

### Validation
On core 3.15.0 from Hex, no local path. `main`: 356 tests, 0 failures. The PR
merged into it with the tags removed: 366 tests, 0 failures, no conflicts.
`mix precommit` passes on both.

**Merged into `main` on 2026-12-31**, with both tags and the `exclude` removed.
