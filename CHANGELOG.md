# Changelog

All notable changes to **PhoenixKitAutomation** are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this
project adheres to [Semantic Versioning](https://semver.org/).

## Unreleased

No migration.

### Added

- **Estonian, Russian and Ukrainian**, following the viewer's language: the pages, the module's own
  nodes, the checks a workflow must pass, the templates, the admin tabs and the permission names.
  Stored errors and run titles stay English in the database and are translated where they are shown.
  Nodes of other modules, what people write and the canvas library's own port names and buttons are
  shown as they are.

### Changed

- Rules shown on a canvas box name their operator in words ("doesn't contain", not "not_contains").
- A template writes its names and its question in the language of whoever creates from it.
- A count of one reads in the singular ("1 step", "1 run").

## 0.2.0 - 2027-01-01

No migration. Change the requirement to `~> 0.2.0`: `~> 0.1.0` does not reach this release.

### Added

- **A failed step's cost counts** (#6). A node can return `{:error, reason, %{cost: cost}}` for an
  attempt that was billed and then failed; `error_cost: true` in its context says so. The cost is added
  to the step and the run, and a run over its budget is not tried again. `phoenix_kit_ai` 0.36.0 uses it.

### Changed

- Requires `phoenix_kit` 3.15.0 or later (`>= 3.15.0 and < 4.0.0`; it was `>= 3.14.1`).
- **Advanced node settings are folded away** (#7), open from the start when one is set or wrong.
- **A budget, deadline or limit that is not a number above 0 is refused** beside its field (#7). It
  quietly became no limit.
- Archive and the test panel's Cancel ask first; New workflow names the modules a template needs;
  Records loads older ones; For each says how many elements it left out (#7).
- Selects, tabs, badges and times are core's own (#9). Ages read "3m ago", in the viewer's language,
  and past a week they are a date.

### Fixed

- **Failure reasons are in words, and settings and item contents stay out of them** (#4). The pages, the
  database, job errors and the log could show a raw Elixir term, or a crash's text with node settings in
  it. Crashes stored by 0.1.0 are shown by the same rule.
- **A node whose linked process crashes fails its own step** and is tried again at once (#4). It took the
  job down, and a trigger took the rest of the tick with it.
- **A damaged stored workflow is reported as damaged** (#5). Nothing runs from it or writes over it, and a
  person's action cannot move a run on it.
- Writes to a workflow deleted elsewhere say so instead of crashing the page (#4).
- An untouched draft is no longer said to be changed elsewhere.
- A migration version that cannot be read is an error, no longer "not
  installed". `mix phoenix_kit.update` could answer that with a migration whose
  rollback drops the module's tables.
- On a host whose Oban tables are older than Oban's schema version 14, the
  every-minute `Tick` cron could not be queued: schedules, polls and Waits stood
  still, and the host's other cron jobs of the same minute were lost with it.
- An address or an event with a map where a filter or a schedule value goes no
  longer ends the page, and a workflow stored with a map in a choice setting
  can be opened.

## 0.1.0 - 2026-12-28

The first release on Hex.

### Requires

- `phoenix_kit` `>= 3.14.1 and < 4.0.0` and Elixir 1.18.
- `mix phoenix_kit.update` after installing: it runs the module's migrations (V1
  and V2) and adds the `automation` queue and the every-minute `Tick` cron to
  the host's Oban config.

### Added

- **Workflows on a canvas**: triggers, logic, data and action nodes wired
  together, with undo, automatic layout, checks before switching on, numbered
  versions and test runs drawn live on the draft.
- **Durable runs** on PostgreSQL and Oban: retries per node, a budget and a
  deadline per run, "Runs at once" per workflow, "For each" and Collect, and
  steps recovered when their worker or job is lost.
- **Operating a run**: pause, step, resume, cancel, breakpoints, approve or
  reject, edit and retry, pass on, skip, and run again from any step.
- **Triggers**: by hand, on a schedule (the site's clock), or polled from another
  module, as things arrive or in a batch at set times. An item starts one run,
  unless "Try failed items again" is on.
- **Nodes from any module** through `automation_nodes/0`, a list of plain maps
  that needs no dependency on this package (`PhoenixKitAutomation.Node`).
- **Admin pages**: Workflows, the editor, Live threads, Runs, the run inspector
  and Records, under the permissions `automation`, `automation.edit` and
  `automation.operate`.

- `mix phoenix_kit.doctor` and `mix phoenix_kit.repair` check the module's tables
  (`expected_schema/0`).

### Good to know

- Nothing is deleted by default: finished runs are kept unless a workflow's
  "Delete finished runs automatically" is ticked.
- A run that only waits for a person holds no slot, so "Runs at once" set to 1
  is not strictly one at a time for a workflow with "Ask a person".
- An HTTP request can be sent up to three times after a timeout or a 5xx
  answer, whatever its method.

### For those who installed it from git

- Retrying a failed step no longer loses its branch when another branch fails
  the run before the step ran again.
- The value of an If or Filter rule is filled in once: an item's own text that
  looks like a placeholder stays text. A rule's field may be written as
  `{{ field }}`.
- Trigger and record keys longer than 300 characters end in a hash, so two that
  start alike are no longer one. An item with such a key, if its trigger offers it
  again, starts once more; a record with one is saved as a new record.
- Credentials in node settings are masked for people who may not edit.
- A rule row left without a field is skipped at run time and flagged before
  switch-on; before, one such row sent every item
  out of the If's wrong port.
- A "Save record" collection longer than 100 characters ends in a hash, like a
  long key; before, it failed the insert on every run.
- Retrying a run whose item key starts with `failed:` no longer crashes, and no
  longer takes another item's key.
- A For each's "Each element as" and a Collect's "Put the list in" and "Keep
  from each" honor templates and a person's edit, like every other setting.
- The run page masks credentials only for people who may not edit, as the
  editor does; editors see them there too.
- A node of a module switched off under Settings → Modules stays known to runs
  but is no longer offered in the palette.
- "Runs at once" is capped at 100, and a Wait at ten years; before, a typo'd huge number was honored or failed the step.
- A gzip answer over a megabyte answers with its first megabyte on older OTPs
  too, instead of spinning until the step timed out.
