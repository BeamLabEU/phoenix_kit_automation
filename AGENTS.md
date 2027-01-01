# AGENTS.md

Guidance for AI agents working on `phoenix_kit_automation`. What the module does, for the people who install it, is in `README.md`.

## Overview

Workflows for PhoenixKit: nodes from any module wired on a canvas, run durably, watched and corrected by people.

- **Depends on:** `phoenix_kit` `>= 3.15.0 and < 4.0.0`, `phoenix_live_flow` `~> 0.1` (the canvas and its JS hook), `phoenix_live_view`, `oban`, `req`, `gettext`. No sibling `phoenix_kit_*` dependency.
- **Consumed by:** no package depends on it. Modules offer nodes by exporting `automation_nodes/0` (plain maps, found by scanning loaded modules): `phoenix_kit_ai` and `phoenix_kit_instagram` do.
- **Admin surface:** `/admin/automation` with Workflows, the editor (`workflows/:uuid`), Live threads (`live`), Runs (`runs`, `runs/:uuid`) and Records (`records`). Tabs carry `live_view:`, so core makes the routes.
- **Module key** `"automation"`; the only setting is `automation_enabled`. Everything else is per workflow, in its `settings` map (keys listed in `Schemas.Workflow`).

## What this module does NOT do

- **No code in workflows.** A template is a lookup and a few filters (`Template`); there is no expression language and no script node.
- **No loops back in a graph.** The only repetition is "For each" to Collect. `Graph.validate/2` refuses a cycle.
- **No exactly-once.** A step whose worker is lost runs again, and HTTP is retried whatever the method. Nodes with outside effects must cope with a repeat.
- **No secret store.** Credentials in node settings are plain text; `Web.Redact` only masks them for people who may not edit.
- **No entries in core's Activity.** Who did what is in this module's own `phoenix_kit_automation_events`.

## Commands

```bash
mix deps.get
mix test.setup         # once: creates phoenix_kit_automation_test (mix test.reset drops and recreates it)
mix test               # needs the database; there is no unit-only mode
mix gettext.extract --merge   # after adding or changing a text, then fill in et, ru and uk
mix precommit          # compile --warnings-as-errors, unused deps, hex.audit, format check, credo --strict, dialyzer, docs --warnings-as-errors, catalogues up to date
```

`precommit` checks the formatting and does not apply it: run `mix format` first. It does not run the tests.

`test_helper.exs` builds the schema on every run, core's chain and then this module's. To run several suites at once on a shared server, lower the pool and the case count together: `PGPOOL=8 mix test --max-cases 6`.

Dependencies are Hex packages. To work against a checkout, export `PHOENIX_KIT_PATH=../phoenix_kit` (or `PHOENIX_LIVE_FLOW_PATH`); never commit a `path:` dependency. `mix.lock` holds core at the **floor**: update the rest with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`.

## Architecture

```
lib/phoenix_kit_automation.ex     the PhoenixKit.Module callbacks
lib/phoenix_kit_automation/
  engine.ex                       how runs move: start, admit, claim, complete, pass on, operate, tick
  workflows.ex                    workflows, versions, switching on and off, queries, pruning
  triggers.ex, triggers/listener  polling, cursors, the inbox / wake-ups from PubSub
  graph.ex, editing.ex            reading and checking a graph / the editor's changes to one (pure)
  node.ex, registry.ex            the node contract / the nodes on offer, cached in :persistent_term
  nodes/builtin.ex                Automation's own nodes
  template.ex, condition.ex       {{ placeholders }} / the rules of If and Filter
  cron.ex, url_guard.ex, json.ex  schedules in the site's clock / which addresses HTTP may call / JSON that answers instead of raising
  log.ex, crash.ex                what the log may say of a reason (its kind) / what may be said of a raise, exit or throw
  gettext.ex, node_words.ex       the module's catalogues / this module's node texts in the viewer's language
  isolate.ex                      runs a node or a trigger where a process it linked to cannot end the job
  templates.ex                    ready-made workflows
  migrations.ex, expected_schema.ex   the chain / its generated manifest
  paths.ex                        every page's address
  schemas/, workers/              Workflow, Version, Run, Step, Event, Record, StoredGraph (a graph column's type) / Step, Tick (every minute), Poll
  web/                            the pages, Display (the canvas), Fields (setting inputs), Redact, Helpers,
                                  StoredWords (stored English, shown translated)
```

**PostgreSQL holds the state; Oban only delivers.** A job's args are a step's uuid. The moduledoc of `Engine` explains arrivals, occurrences and "For each"; read it before changing the engine.

- **Run:** `queued` → `running` ⇄ `paused` → `succeeded` / `failed` / `cancelled`.
- **Step:** `ready` → `running` → `succeeded` / `failed` / `skipped` / `cancelled`, or `waiting` for a time (`wake_at`) or for a person (`wake_at` nil).
- **Workflow:** `draft`, `active`, `paused` (shown as "Off"), `archived`.
- **PubSub:** everything goes to `Engine.topic/0` through core's `PhoenixKit.PubSubHelper`, after the transaction. Pages reload on a short timer, not on every message.

### Tables

All eight are created by this module's chain and named `phoenix_kit_automation_*`: `workflows`, `versions`, `runs`, `steps`, `arrivals`, `events`, `trigger_inbox`, `records`. `arrivals` and `trigger_inbox` have no schema module, so a query on them must pass the prefix itself. A run's rows go with it (`ON DELETE CASCADE`); the inbox row and the records stay.

## Conventions

- **Core pin:** keep the compound form (`>= 3.15.0 and < 4.0.0`). A three-segment `~> 3.15.0` locks out every later core minor for hosts. Using anything newer than the floor means raising it in the same change: `mix.exs`, `README.md`, this file, `CHANGELOG.md`, the conformance test, then `PHOENIX_KIT_FLOOR=1 mix deps.get`.
- **Links** go through `PhoenixKitAutomation.Paths`; a test fails on `Routes.path` elsewhere.
- **Permissions:** `automation` opens the pages, `automation.edit` changes workflows, `automation.operate` acts on runs. The template hiding a button is not a check: every event that changes something asks `edit?/1` or `operate?/1` again.
- **An event's params are client input.** Guard their shape; every LiveView ends in a catch-all `handle_event/3`.
- **What people who may only look see** goes through `Web.Redact`, on the canvas and in the panels.
- **Settings from a form or a node may be anything.** They are capped or defaulted where they are read, not only where they are saved: a graph can be stored by code. A cap the editor can exceed must also be applied when it saves, so the page shows what the engine does.
- **A draft may be unfinished.** The editor saves on every change, so a half-filled setting is kept and reported by `Graph.validate(graph, strict: true)`, which switching on runs. Never drop it while reading the form.
- **`enabled?/0` never raises.** Switched off means that nothing new starts by itself; runs going carry on.
- **daisyUI 5 only**, no inline `<script>`, `<style>` or event handlers (`conventions_test.exs`).
- **Logs and events** carry uuids, kinds and exception classes, not an item's contents.
- **Comments** say why, in plain words.

### Landmines

- **A unique job names its `states:`**, without `suspended`. Oban's defaults include it, and on an Oban schema older than version 14 the insert raises; for a cron worker that loses every cron job of the minute.
- **Lock order is run, then step.** Admission takes the workflow's advisory lock (`pk_automation:<uuid>`), then the runs. Another order can deadlock.
- **Every claim bumps `fence`.** Completion checks it, so a worker that lost its lease writes nothing. Anything that takes a step from its worker must bump it too.
- **A node never runs inside a transaction.** Its result, the arrivals, the new steps and their jobs commit together afterwards.
- **`finished_at` says whether a cancelled step had answered.** `reopen/1` revives only those without it, so a retried step has it cleared. Leaving it set loses the branch while the run still succeeds.
- **`dedupe_key` can carry a mark**, `failed:<end of the run's uuid>:<key>`, when an item was freed for another try. An item's own key may start with `failed:` too: only the run's own mark is taken off.
- **Keys and collections are fitted to their columns** by `Engine.fit_key/2`. Cutting alone makes two long keys one.
- **A trigger's cursor moves only when every item of the poll started.** Skipping an item that failed would drop every item of an outage; see `dev_docs/plans/2026-12-24-pr-decisions.md`.
- **A setting added to a node later** needs `absent:` when nodes saved before it meant something else than its `default:`.
- **A Collect's settings are resolved without a step**, against the item its "For each" started with.
- **Answers from outside** are read under a byte budget, inflated under the same one, and every redirect is checked by `UrlGuard` again.

Decisions already argued through are in `dev_docs/plans/`. Read them before reopening one.

## Translations

English, Estonian, Russian and Ukrainian, in the module's own catalogues: `priv/gettext/default.pot` and `priv/gettext/{en,et,ru,uk}/LC_MESSAGES/default.po`. Core sets the process locale; the backend is `PhoenixKitAutomation.Gettext`. A file bound to it says `use Gettext, backend: PhoenixKitAutomation.Gettext` (in a LiveView, after `use PhoenixKitWeb, :live_view`, which binds core's).

- After adding or changing a text: `mix gettext.extract --merge` (`precommit` checks the catalogues are current), then fill `msgstr` in et, ru and uk. No entry stays empty or `fuzzy` (the merge marks guesses `fuzzy`: read each one). `en` keeps empty `msgstr`.
- `test/gettext_scan_test.exs` reads the sources for literals outside gettext. A literal that is no reader's word goes in its `@allow`, with the reason.
- A count goes through `ngettext`. A sentence is one msgid with `%{names}`, never glued from pieces; markup inside it goes through `Web.Helpers.sentence/1` and `mark/1`. Where a word is a verb in one place and a noun in another, use `pgettext` (`pgettext("verb", "Run")`).
- **Node specs are cached** for the whole VM, in English. `nodes/builtin.ex` only marks them (`gettext_noop`); `NodeWords` translates at display, and only this module's nodes. A new text of a built-in node is `gettext_noop` there. Other modules' nodes are shown as they are.
- **Module attributes are computed when compiling**: a translated text never goes in one.
- **Keys stay English**: categories (colour and grouping), port names (the pages show them as the canvas does), statuses, setting keys, `{{ placeholders }}`, collections.
- **A default a person reads** (the question, the Fail message) is shown translated and never written back: `NodeWords.shown_settings/2` and `unshown_params/3`.
- **Stored text stays English**: errors, events, run titles, version notes. Workers have no viewer, and code compares some of it. `Web.StoredWords` translates the module's own sentences when a page shows them and leaves anything else as stored: a new stored sentence gets a clause there, and one with a value in it is matched with the error's kind, so that a provider's sentence that opens the same stays whole. No check may read a translated string.
- **A person's text is never translated.** A template writes its names and its question in the language of whoever creates from it; from then on they are that person's. The AI instructions in templates stay English.
- The server log and developer errors stay English.
- The canvas (`phoenix_live_flow`) draws port names and its own zoom and remove buttons itself, in English; only its empty text can be passed in.

### Glossary

Core's words where core has one. Use these and no synonyms.

| English | Estonian | Russian | Ukrainian |
|---|---|---|---|
| Automation | Automatiseerimine | Автоматизация | Автоматизація |
| workflow | töövoog | рабочий процесс | робочий процес |
| run (noun) | käivitus | запуск | запуск |
| run (verb) | käivitama | запустить | запустити |
| step | samm | шаг | крок |
| node | sõlm | узел | вузол |
| trigger | päästik | триггер | тригер |
| item | üksus | элемент | елемент |
| element (of a list) | element | элемент списка | елемент списку |
| input / output | sisend / väljund | вход / выход | вхід / вихід |
| draft | mustand | черновик | чернетка |
| Live threads | Aktiivsed käivitused | Активные запуски | Активні запуски |
| record | kirje | запись | запис |
| version | versioon | версия | версія |
| switch on / off | sisse / välja lülitama | включить / выключить | увімкнути / вимкнути |
| queue | järjekord | очередь | черга |
| canvas | lõuend | холст | полотно |
| rule | reegel | правило | правило |
| breakpoint | katkestuspunkt | точка останова | точка зупину |
| budget | eelarve | бюджет | бюджет |
| deadline | ajapiirang | предельная длительность | гранична тривалість |

Russian addresses the reader as «вы» (lower case) and keeps «ё»; Russian and Ukrainian quote with «», Estonian with „“; Ukrainian writes the apostrophe as `'`. Units: ru мин / ч, uk хв / год, et min / t.

## Database & migrations

- `PhoenixKitAutomation.Migrations` is at **V2**. The version is a `COMMENT ON TABLE phoenix_kit_automation_workflows`; every statement guards itself and is qualified with the prefix. It is read through core's `ModuleChain`, which raises when it cannot; never turn that into 0, which means "not installed".
- `down` to 0 drops the tables with their data.
- `expected_schema/0` returns the generated `PhoenixKitAutomation.ExpectedSchema`, which `mix phoenix_kit.doctor` and `repair` check hosts against. `expected_schema_test.exs` fails while it is stale.

**Adding a version:** add `step(N, :up | :down, prefix)` and `statements(N, prefix)`, raise `@current_version`, list it in the moduledoc, then regenerate the manifest from a core checkout against a scratch database:

```bash
createdb pk_automation_manifest
cd ../phoenix_kit && PGDATABASE=pk_automation_manifest MIX_ENV=test mix run dev_docs/squash/generate_module_manifest.exs \
  --migrations PhoenixKitAutomation.Migrations \
  --source ../phoenix_kit_automation/lib/phoenix_kit_automation/migrations.ex \
  --module PhoenixKitAutomation.ExpectedSchema --app phoenix_kit_automation \
  --output ../phoenix_kit_automation/lib/phoenix_kit_automation/expected_schema.ex
dropdb pk_automation_manifest
```

## Testing

- **A fix comes with a test that fails without it.**
- `DataCase` has `graph/2` (a graph from a short description), `workflow/2` (saved and switched on) and `drain/1` (runs the queued jobs until none is left). `LiveCase` adds the pages, as an owner or `as_viewer/1`. `Test.Nodes` has nodes that fail, wait, cost or are slow, and feeds to poll.
- HTTP never leaves: `config :phoenix_kit_automation, :req_options` sets an adapter.
- Known noise: Req's deprecation warning about a function as `adapter`.
- Guards for what would only break in a host: `core_pin_conformance_test.exs`, `conventions_test.exs`, `expected_schema_test.exs`, `paths_test.exs`.

## Versioning & releases

The version is `@version` in `mix.exs`; `version/0` reads it. Steps: set the date in `CHANGELOG.md` (`## x.y.z - YYYY-MM-DD`), `mix precommit` and `mix test`, commit, push and check it landed, `mix hex.publish --yes`, and only then tag. **Tags are bare versions** (`0.1.0`): `source_ref` in `mix.exs` relies on it. Publishing waits for the maintainer's word.

Commit messages start with `Add`, `Update`, `Fix`, `Remove` or `Merge`.

## Review files

- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

## Open points

- Credentials in node settings are plain text; the lasting answer is core's Integrations.
- Switching workflows on and off, and what people do to runs, is not in core's Activity.
- With the module switched off, runs already queued are still admitted.
- List pages query in `mount`, so they load twice.
- A schedule inside the hour skipped in spring does not run that day.
