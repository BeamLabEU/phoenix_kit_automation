# Code Review: PR #10 — Add Estonian, Russian and Ukrainian translations

**Reviewed:** 2027-01-01
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** 26a67d6fcaa0a2fde22bf2a965402ec52601b6f8

---

## Summary

The module gets its own Gettext backend and catalogues in English, Estonian,
Russian and Ukrainian (564 texts each). The whole `lib/` diff was read, and the
entries of the three catalogues beside their English. The design holds:

- **Nothing translated is stored or compared by accident.** The functions that
  now answer in the viewer's language (`Graph.validate/2`, `Cron.describe/1`,
  `Json.error_text/1`) have their callers in the pages; the engine only matches
  on `{:ok, _}`. What is stored in the viewer's language is what becomes a
  person's own text: a new node's name, a copy's name, a template's names and
  question.
- **The node registry stays English in `:persistent_term`**, and each page
  translates a copy. No spec is translated twice.
- **`StoredWords` covers the engine's sentences.** It was compared with
  `Engine.error_message/1` clause by clause, with the two errors written without
  it (budget, deadline) and with the run titles and version notes.
- **The locale is the right one.** Core sets the process-global locale to the
  base language, which is what this backend reads; `gettext_backend` on tabs and
  permissions, and `Number.format/2` with `locale: :current`, are in core 3.15.0,
  the floor.
- The "Advanced" section opens by the settings' keys and no longer by looking
  for a label inside a problem's text, which a translation would have broken.

**Verdict: sound; merge with the fix below.**

## Fixed

Test: `test/phoenix_kit_automation/pr10_review_test.exs`. Its first test fails on
the PR's own code.

### BUG - MEDIUM: the node search finds every built-in node by "automation"
`editor_live.ex`, `filter_palette/2`. The PR adds the node's key to the searched
words, so that a node can be found by its English key in any language. All
built-in keys start with `automation.`, so "on", "to", "at", "mat" or "auto"
matched every one of them, in every language. Before, "on" left only the nodes
with it in their name, description or category. Now the key's own part is searched
(`run_workflow`), and the whole key once a dot is typed
(`automation.run_workflow`).

## Not changed

### NITPICK: each open editor and run page holds its own copy of the registry
`NodeWords.registry/1` builds new maps, where the page used to hold a reference to
the shared term. It is small next to a page's other state, and English pays it too.
Worth a look only if the number of nodes grows a lot.

### NITPICK: a person's title that equals the module's own is translated
An item titled exactly "Test run" by its source reads "Тестовый запуск".
`runs.title` has nothing that says who wrote it; the stored value is untouched.

## Checked and found right

- A default shown translated (the question, the Fail message) is not written back,
  also when nothing was stored; clearing it stores the empty text.
- A sentence with markup in it (`sentence/1`, `mark/1`): a translation that moves
  or drops a part renders, and what people wrote is escaped as before.
- No translation is itself another entry's English text, and no number was lost
  or changed in one.
- The Estonian and the Ukrainian still need a native reader, as the author says.

## Gate

419 tests, 0 failures, on the merge with `main` (`6234f3f`). Compile with warnings
as errors, format, `credo --strict`, docs, unused deps, `hex.audit` and
`gettext.extract --check-up-to-date` are clean. Dialyzer passes:
its three warnings are the generated backend's, which the PR ignores, and the two in
`engine.ex` and `editor_live.ex` the author saw do not appear with the dependencies
now on `main`.
