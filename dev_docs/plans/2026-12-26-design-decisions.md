# Design decisions (2026-12-26)

Leftovers from the review rounds of PR #3, settled with the external AI panel.
Panel: codex (GPT-6.3-Astra), grok (Grok 4.7), vibe (Mistral Large 4), kimi (K3.1 Pro; its first run stopped after CS7 and was rerun on the rest), agy (Gemini 4 Neon; its first run was refused a tool permission and was rerun told to use no tools). Each seat gave a verdict per item on a brief with file:line context; decisions below follow the arguments, not the vote count. Items marked **Max** are not built: they are data-model, hard-to-undo or visible security/policy calls.

| # | Question | Decision | Why |
|---|---|---|---|
| A1 | Retry re-runs steps that finished late | Only unfinished cancelled steps are revived; a late-finished step's stored emission resumes once on its port; ambiguous results stay stopped with a run event | No repeated HTTP POST or paid call; no new status or column. |
| A2 | No manual Run | Run button for operate; runs the published version when there is one | Handler existed; texts pointed at it. |
| A3 | Switching On publishes the draft | `Workflows.reactivate/2` resumes the published version; publishing stays an editor action | An unfinished draft must not go live from the list. |
| A4 | Version rows grow, loaded in render | Light summaries loaded outside render, active version always listed, unchanged draft reuses the latest version (rerun path too) | No pruning and no kind column (those would be data-model work). |
| A5 | For each quadratic | Arrivals counted with count(*), payloads read once collection completes | Child input contract unchanged. |
| A6 | Run page reloads full steps | Light projection (with ports); full data only for the inspected step | Memory and DB transfer. |
| A7 | Waiting runs hold concurrency slots | **Semantics unchanged**; hint shows runs queued behind waiting ones | max_concurrency often protects a rate-limited API. |
| A8 | Runs page cut at 100 | "Showing the newest N runs" + "Load older" (the limit grows by 100; live reloads keep it; filter change resets) | No cursor needed: the query orders by time then uuid, so nothing repeats or goes missing. |
| A9 | Schedule catch-up after switch-on | Schedule/batch cursor reset on off→active (legacy slot too); item cursors kept | No run for a minute that passed while off. |
| A10 | HTTP body buffered before the cap | Streamed under a 1 MB budget; gzip/deflate inflated under the same budget; JSON decoded only when complete | Memory exhaustion hardening. |
| A11 | Loop guard depth-only | **Keep** and document | Refusing cycles breaks self-paging. |
| A12 | Actorless reruns held like child runs | Documented on rerun_from/3 (pass actor:) | A column would be data-model work for an edge case. |
| A13 | Retry cap counts pruned rows | Help-text caveat | A durable counter is data-model work. |
| A14 | Held-trigger badge hover-only | Problems-panel line with trigger, time and readable reason | Reachable on touch/keyboard. |
| A15 | earlier_failures LIKE | **No change** | Measure first; an index is a migration. |
| A16 | Ports break json_safe | Ports become an opaque placeholder | One clause. |
