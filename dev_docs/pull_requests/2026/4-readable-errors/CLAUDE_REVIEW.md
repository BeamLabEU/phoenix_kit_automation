# Code Review: PR #4 — Fix raw Elixir terms and crash texts shown to users, stored and logged

**Reviewed:** 2026-12-28
**Reviewer:** Claude (claude-opus-5-6)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** 98cbae802df5386738cfc96d35de1553cc3c5c10

---

## Summary

The diff of `lib/` was read in full, with the parts of `engine.ex`,
`workflows.ex` and the editor around it, and the description's claims traced to
the code.

**Verdict: sound; merge with the fixes below.** The fixes are one commit on top
of a merge of the PR into `main` (no conflicts). Their tests are in
`test/phoenix_kit_automation/pr4_review_test.exs`; the failures were seen first
on the PR's own code.

## Fixed

### BUG - MEDIUM: a reason the database cannot hold left the step running
`engine.ex`, `describe_error/1`. The PR refuses bytes that are no UTF-8, and a NUL,
in a plain string reason only. In a `RuntimeError`'s text (`raise "bad answer: " <>
body`), an HTTP error, a Fail node's text, a port's name or a `:not_a_list` value they
still reached the insert. Storing the step then raised: it stayed `running`, the
failure was not recorded, and the job's error was a `Jason.EncodeError` or
`Postgrex.Error`. The same happened with a term in `{:unknown_port, term}`, which
has no text form. The gap is older than the PR. Every text is now cleaned
(`Crash.clean/1`) where the error is described; such a term, and one in
`:http_status` or `:raised`, gets the general sentence. The Test panel cleans a
crash's text too.

### BUG - MEDIUM: a password in an address could reach the log
`engine.ex`, `log_words/1`. A failed poll's words were cut at 500 characters before
the addresses in them were masked. One cut before its "@" was not recognised, and
the user and password were logged. The PR handles this for texts stored by earlier
releases (`Crash.stored/2`); that rule is now `Redact.cut_text/1`, used by both.

### NITPICK: a crash without a text was said not to be recorded
`web/helpers.ex`, `error_words/1`. `{:error, {:exit, 1}}` from a node stores "The server
log says what kind of failure it was", but the page took it for an old release's
crash and showed "The reason was not recorded in words", hiding where to look.

### NITPICK: a provider's line breaks went into the log
`engine.ex`, `log_words/1`. A service's answer could write what looks like a log
line of its own. Breaks and control characters are now a space. (Also named in the
author's own review.)

## Not changed

- **An atom of a third-party node has no words now.** `{:error, :rate_limited}` was
  shown as `:rate_limited`; it is now the general sentence, and only the log and
  `error.kind` name it. A workflow that compares `error.message` with such a text stops
  matching; one that uses `error.kind` does not. This is the PR's stated rule and
  `Node` documents it, but it is worth a line in the release notes.
- **The AI module's catalogue quotes parts of some reasons** (`{:prompt_error, other}`,
  `{:unsupported_option, …}`). The PR only recognises the whole reason quoted back.
  That belongs in `phoenix_kit_ai`.
- **Telling an old stored term from a sentence is by shape** (`Helpers.error_words/1`),
  with the misses the description lists. Acceptable: it only affects what is shown.
- `Workflows.update_settings/2` and `save_graph/2` still announce a save that changed
  nothing, unlike `update/2`. Harmless apart from a reload.

## Checked and holds

- The reasons the AI nodes return of their own (`:schema_required`, `:not_a_video`,
  `:no_uploader`, `{:schema_mismatch, _}`…) are in the current AI catalogue.
- The workflow, version and trigger reasons of `Engine` and `Workflows` that reach a
  page have words there.
- `error.kind`, the retry rule and `{:fatal, _}` are unchanged. The version insert's
  foreign key error rolls back as `:not_found`.
- Not looked at in a browser.

## Checks

280 tests, 0 failures. Compile with warnings as errors, unused deps, `hex.audit`,
format, `credo --strict`, dialyzer and docs pass.

---

## Rechecked on core 3.15.0, 2026-12-31

It uses nothing of core that changed.
See `dev_docs/reviews/2026-12-31-core-3.15.0/CLAUDE_REVIEW.md`.
