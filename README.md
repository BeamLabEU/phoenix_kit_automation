# PhoenixKit Automation

Workflows for PhoenixKit, in the spirit of n8n, Zapier and Make: a node
canvas, triggers, AI and logic nodes, durable runs on Oban, and pages to
watch, pause, step through, inspect and correct running work.

## What it does

- **Workflows** are graphs of nodes drawn on a canvas
  ([`phoenix_live_flow`](../phoenix_live_flow)). Each node has typed
  settings (with `{{ item.path }}` templates), input and output ports, and a
  test panel that runs the draft against a sample item or one fetched from
  the trigger.
- **Versions**: turning a workflow on freezes its graph as a version; runs
  already going keep the version they started with.
- **Runs** are durable: every step of every item is a row, executed by Oban
  workers. A run survives a restart, retries per node, stops at its budget
  or deadline, and respects the workflow's `max_concurrency`.
- **Pause, step, resume, cancel**; **breakpoints** on nodes (a run pauses
  before them); **approve / reject** for "Ask a person" steps; **edit and
  retry** a failed step (its input or its settings), **pass on** or **skip**
  it, or **run again from here** as a new run with changes (not from a node
  inside a "For each": run again from the For each). Carrying on a failed
  run (retry, skip) brings back the branches its failure cancelled.

  Known limits: a breakpoint stops a running run; a step that became ready
  while the run was already paused is released by Resume like any other (use
  Step to go one at a time). A person's retry is admitted at once, even over
  `max_concurrency`. The budget is checked after each step's cost, so
  parallel steps can overshoot it by one round.
- **Live threads**: every run going on right now, which stage each item is
  at, with pause / resume for one run or all.
- **Records**: results saved by the "Save record" node, per collection.
- **Templates**: start a workflow from a ready-made one (Instagram judging,
  the indexing pipeline).

## Nodes come from modules

Automation ships the trigger, logic and data nodes (Start by hand, On a
schedule, If, Filter, Switch, For each, Collect, Merge, Set fields, Wait,
Ask a person, Fail the run, HTTP request, Save record, Run a workflow). Any PhoenixKit module, or a host
module listed in `config :phoenix_kit_automation, node_providers: [...]`,
adds its own by exporting `automation_nodes/0`, a list of plain maps (no
dependency on this module): see `PhoenixKitAutomation.Node`.

- `phoenix_kit_ai`: Describe image, Judge, Classify, Tag image, Read text
  in image, Ask a model, Embed text, Transcribe audio.
- `phoenix_kit_instagram`: New Instagram media, New Instagram post
  (triggers), Get Instagram post.

## Admin pages

`Automation` in the admin sidebar: Workflows, the editor
(`automation/workflows/:uuid`), Live threads (`automation/live`), Runs and
the run inspector (`automation/runs/:uuid`), Records.

Permissions: the module key `automation`; `automation.edit` (change
workflows) and `automation.operate` (start, pause, decide, retry runs).
An Owner always may.

## Status

Local only (not published). Depends on `phoenix_live_flow`, which is not
on Hex yet: point at a checkout with `PHOENIX_LIVE_FLOW_PATH=../phoenix_live_flow`.
