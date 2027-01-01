# PhoenixKit Automation

[![Hex.pm](https://img.shields.io/hexpm/v/phoenix_kit_automation.svg)](https://hex.pm/packages/phoenix_kit_automation)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/phoenix_kit_automation)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Workflows for PhoenixKit, in the spirit of n8n, Zapier and Make: a node
canvas, triggers, AI and logic nodes, durable runs on Oban, and pages to
watch, pause, step through, inspect and correct running work.

## What it does

- **Workflows** are graphs of nodes drawn on a canvas
  ([`phoenix_live_flow`](https://hex.pm/packages/phoenix_live_flow)). Each node has typed
  settings (with `{{ item.path }}` templates), input and output ports, and a
  test panel that runs the draft against a sample item or one fetched from
  the trigger.
- **Versions**: turning a workflow on freezes its graph as a version; runs
  already going keep the version they started with.
- **Runs** are durable: every step of every item is a row, executed by Oban
  workers. A run survives a restart, retries per node, stops at its budget
  or deadline, and respects the workflow's `max_concurrency`. A run that
  only waits for a person ("Ask a person") holds no slot, so the queue keeps
  moving while staff review; answered, it carries on at once. A run at a
  Wait keeps its slot. "Hold the queue when this many wait for a person"
  (off by default) stops new runs while that many wait.
- **Run history is kept**: nothing is deleted automatically unless a
  workflow's "Delete finished runs automatically" box is ticked (off for
  every workflow, new or upgraded; a "keep for" number saved before the
  box existed does not switch it on). Ticked, finished runs older than its
  days (30 when blank) are deleted within the hour; saved records and
  trigger keys stay. While runs are kept, an item that failed three times is
  not tried again by "Try failed items again".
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
  the indexing pipeline). Both need `phoenix_kit_ai` and
  `phoenix_kit_instagram`.

## Requirements

| Dependency | Version |
|---|---|
| Elixir | `~> 1.18` |
| PhoenixKit | `>= 3.15.0 and < 4.0.0` |
| Phoenix LiveView | `~> 1.1` |
| Oban | `~> 2.20`, the host's own instance (queue `automation`, one cron) |
| PostgreSQL | the host's, through PhoenixKit |

AI nodes come with `phoenix_kit_ai`; everything else works without it.

## Nodes come from modules

Automation ships the trigger, logic and data nodes (Start by hand, On a
schedule, If, Filter, Switch, For each, Collect, Merge, Set fields, Wait,
Ask a person, Fail the run, HTTP request, Save record, Run a workflow). Any PhoenixKit module, or a host
module listed in `config :phoenix_kit_automation, node_providers: [...]`,
adds its own by exporting `automation_nodes/0`, a list of plain maps (no
dependency on this module): see `PhoenixKitAutomation.Node`.

- `phoenix_kit_ai`: Describe image, Judge, Classify, Tag image, Read text
  in image, Ask a model, Embed text (one text, its sentences, or a list),
  Transcribe audio, Video frames and sound (ffmpeg on the server).
- `phoenix_kit_instagram` (not on Hex yet): New Instagram media, New Instagram post
  (triggers), Get Instagram post.

A host's own node is one map and one function:

```elixir
defmodule MyApp.AutomationNodes do
  def automation_nodes do
    [
      %{
        key: "my_app.price",
        name: "Look up the price",
        category: "My app",
        settings: [%{key: "sku", label: "SKU", type: :template, default: "{{ sku }}"}],
        run: {__MODULE__, :price}
      }
    ]
  end

  # The item, the settings with their templates filled in, and the run's context.
  def price(_item, %{"sku" => sku}, _ctx) do
    case MyApp.Catalogue.price(sku) do
      nil -> {:error, {:fatal, "no such SKU"}}
      price -> {:ok, %{"price" => price}}
    end
  end
end
```

```elixir
config :phoenix_kit_automation, node_providers: [MyApp.AutomationNodes]
```

A node may run more than once for the same item (a retry, a lost worker), so
one with an outside effect needs a key of its own to recognise a repeat:
`ctx.step_uuid` stays the same across the tries of a step.

A run can also be started from code:

```elixir
{:ok, run} =
  PhoenixKitAutomation.Engine.start_run(workflow_uuid, %{"sku" => "A-17"},
    dedupe_key: "order-17",   # a second start with this key is {:error, :duplicate}
    actor: user.uuid
  )
```

## Admin pages

`Automation` in the admin sidebar: Workflows, the editor
(`automation/workflows/:uuid`), Live threads (`automation/live`), Runs and
the run inspector (`automation/runs/:uuid`), Records.

Permissions: the module key `automation`; `automation.edit` (change
workflows) and `automation.operate` (start, pause, decide, retry runs).
An Owner always may.

The pages are in English, Estonian, Russian and Ukrainian, following the
viewer's language. Nodes from other modules show their own texts, and what
people write (names, notes, items) is shown as written. The canvas library
draws port names and its zoom buttons itself, in English.

## Installing in a host

1. Dependency (needs `phoenix_kit` 3.15.0 or later):

   ```elixir
   {:phoenix_kit_automation, "~> 0.2.0"},
   ```

   `phoenix_live_flow` (the canvas) comes with it. Inside this
   repo `PHOENIX_LIVE_FLOW_PATH=../phoenix_live_flow` points that
   dependency at a checkout instead.
2. `mix phoenix_kit.update`: runs this module's migrations (its own chain,
   version in a comment on `phoenix_kit_automation_workflows`) and adds the
   module's Oban queue and cron to the host's config. Where a host keeps
   its Oban config by hand, add them yourself:
   - queue `automation: 10` (raise it to run more steps at once);
   - cron `{"* * * * *", PhoenixKitAutomation.Workers.Tick}` (wakes
     waits, expires leases, polls triggers, runs schedules, and deletes
     old finished runs of the workflows that ask for it). Without it
     nothing scheduled ever runs.
   The trigger listener waits for the host's PubSub, so the order of
   PubSub and PhoenixKit's supervisor in the host's application does not
   matter.
3. Switch the module on under Settings → Modules, and grant
   `automation`, `automation.edit` and `automation.operate` as needed.
4. A host's own nodes: a module exporting `automation_nodes/0`, listed in
   `config :phoenix_kit_automation, node_providers: [MyApp.AutomationNodes]`.
5. Optional: `config :phoenix_kit_automation, oban_name: MyOban` when
   the host's Oban instance is not named `Oban`; `allow_internal_urls:
   true` lets the HTTP node call internal addresses (off by default).

Each workflow's settings also have "Try failed items again" (a trigger
starts an item whose run failed once more on its next look, up to three
runs per item; failed runs count only while they are kept) and "Delete
finished runs automatically" (off by default, see "Run history is kept").

## Security

- **Editors are trusted.** A workflow can read any stored file, call any public
  address and send what it reads to an AI provider. Give `automation.edit` and
  `automation.operate` only to people who may do that.
- **Credentials in node settings are stored as plain text** in the workflow, its
  versions and its steps. Values under names like `Authorization` or `token`,
  and those in addresses, are masked for people who may only look; editors see
  them, and operators do when they edit a step. A secret inside a request body
  or a prompt is not recognised.
- **The HTTP node refuses internal addresses**, on every redirect too. A name
  that resolves differently between that check and the call (DNS rebinding) is
  not caught: where it matters, limit outgoing traffic on the network as well.
- **An HTTP request may be sent more than once**: a timeout or a 5xx answer is
  tried again, up to three times, whatever the method.

## Troubleshooting

| What you see | Why | What to do |
|---|---|---|
| Runs stay queued, "Held: the workflow is switched off" | Runs that start by themselves wait until their workflow is on | Switch the workflow on |
| Runs stay queued, "Waiting for a free slot" | "Runs at once" is reached; a run at a Wait keeps its slot | Raise it, or finish or cancel the runs going |
| Runs stay queued, "Held: N waiting for a person" | "Hold the queue when this many wait for a person" is reached | Answer some of them, or raise the limit |
| A run is running but no step moves | The host's Oban does not run the `automation` queue | Add the queue (see "Installing in a host") |
| Schedules, Waits and polling triggers never fire | The `Tick` cron is missing. Schedules and triggers also stop while the module is switched off; Waits do not | Add the cron; check Settings → Modules |
| "Trigger held back" in the editor | A run for one item could not be started; the trigger holds its place rather than lose the item | The badge names the item and the reason |
| An item does not start again | Each item's key starts one run | Tick "Try failed items again", or run it by hand |
| A node is missing from the palette | Its module is not installed, or is switched off | Settings → Modules |
| The HTTP node refuses an address | It is internal, or does not resolve | `allow_internal_urls: true`, if you mean it |

## Removing this module

Taking the dependency out leaves the tables and their rows. The migration that
`mix phoenix_kit.update` wrote drops all eight, with every workflow, run and
record, when it is rolled back. The `automation_enabled` setting belongs to core
and stays, and so do the queue and the cron in the host's Oban config.

## Development

```bash
mix deps.get
mix test.setup   # once: creates phoenix_kit_automation_test
mix test         # PGHOST, PGUSER, PGPASSWORD, PGDATABASE, PGPOOL are read
mix precommit    # compile, unused deps, hex.audit, format, credo, dialyzer, docs
```

`AGENTS.md` has the architecture, the conventions and what is easy to break.

## License

MIT
